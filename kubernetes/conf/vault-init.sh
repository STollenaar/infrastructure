#!/bin/bash
# Initialises a fresh Vault and stores its break-glass material in SSM:
#   /vault/root               root token
#   /vault/recovery_keys/1..5 recovery key shares (5 shares, threshold 3)
# The seal is awskms, so there are no unseal keys: KMS unseals. Recovery keys
# are what generate-root / rekey / seal migration need (3 of the 5).
# Runs as the vault-unseal IAM user, which can create these two parameters but
# not overwrite them (aws/iam/data.tf, VaultInitStoreBreakGlass).

RECOVERY_SHARES=5
RECOVERY_THRESHOLD=3
PARAMS="/vault/root"
for i in $(seq 1 $RECOVERY_SHARES); do PARAMS="$PARAMS,/vault/recovery_keys/$i"; done

apk add aws-cli jq

# AWS_REGION comes from the job; fail early rather than at the SSM writes.
[ -n "$AWS_REGION" ] || { echo "AWS_REGION is not set." >&2; exit 1; }

nc -zvw30 $VAULT_ENDPOINT $VAULT_PORT

# TLS: VAULT_CACERT is set on the job (internal CA, kubernetes/vault_tls.tf).
export VAULT_ADDR="https://$VAULT_ENDPOINT:$VAULT_PORT"

# `vault operator init -status` exits 2 both for "not initialised" and for
# client/transport errors (e.g. TLS mismatch), so don't trust exit codes: read
# .initialized from `vault status -format=json`, which prints JSON when sealed
# or unsealed and nothing on a connection error. Retry for up to 15 minutes
# (Vault restarting, or still on the old listener during a change).
INITIALIZED=""
for attempt in $(seq 1 90); do
    INITIALIZED=$(vault status -format=json 2>/dev/null | jq -r '.initialized' 2>/dev/null)
    case "$INITIALIZED" in true|false) break ;; esac
    echo "Vault status unavailable (attempt $attempt), retrying in 10s." >&2
    sleep 10
done
case "$INITIALIZED" in
    true) echo "Vault already initialised, nothing to do."; exit 0 ;;
    false) ;;
    *) echo "Could not get Vault init status." >&2; exit 1 ;;
esac

# Never generate keys we can't store. If the old values are still there, a
# human has to look at them and remove them before a re-init.
EXISTING=$(aws ssm describe-parameters \
    --parameter-filters "Key=Name,Option=Equals,Values=$PARAMS" \
    --query 'length(Parameters)' --output text) || {
    echo "Pre-flight: cannot check SSM, refusing to initialise." >&2; exit 1; }
if [ "$EXISTING" != "0" ]; then
    echo "Pre-flight: /vault/root or /vault/recovery_keys/* already exists. Remove the old" >&2
    echo "values by hand before re-initialising; refusing to initialise." >&2
    exit 1
fi

# With awskms auto-unseal, -key-shares/-key-threshold don't apply and
# unseal_keys_b64 is empty; init returns recovery_keys_b64.
INIT_RESPONSE=$(vault operator init -recovery-shares=$RECOVERY_SHARES \
    -recovery-threshold=$RECOVERY_THRESHOLD -format=json) || {
    echo "vault operator init failed." >&2; exit 1; }

ROOT_TOKEN=$(echo "$INIT_RESPONSE" | jq -r '.root_token')
GOT=$(echo "$INIT_RESPONSE" | jq -r '.recovery_keys_b64 | length')
if [ "$GOT" != "$RECOVERY_SHARES" ] || [ -z "$ROOT_TOKEN" ] || [ "$ROOT_TOKEN" = "null" ]; then
    echo "Unexpected init response ($GOT recovery keys); nothing stored." >&2
    exit 1
fi

store() {
    for attempt in 1 2 3 4 5; do
        aws ssm put-parameter --name "$1" --value "$2" --type SecureString --no-overwrite >/dev/null && return 0
        echo "put-parameter $1 failed (attempt $attempt), retrying." >&2
        sleep $((attempt * 5))
    done
    return 1
}

# Store everything we can even if one write fails, so as little as possible is
# lost; the job then fails so it gets looked at.
FAILED=0
store /vault/root "$ROOT_TOKEN" || { echo "FAILED to store /vault/root." >&2; FAILED=1; }
for i in $(seq 1 $RECOVERY_SHARES); do
    KEY=$(echo "$INIT_RESPONSE" | jq -r ".recovery_keys_b64[$((i - 1))]")
    store "/vault/recovery_keys/$i" "$KEY" || { echo "FAILED to store /vault/recovery_keys/$i." >&2; FAILED=1; }
done
unset INIT_RESPONSE KEY ROOT_TOKEN
[ "$FAILED" = "0" ] || exit 1
echo "Vault initialised; root token and $RECOVERY_SHARES recovery keys (threshold $RECOVERY_THRESHOLD) stored in SSM."
