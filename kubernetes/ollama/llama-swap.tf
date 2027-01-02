# llama.cpp behind llama-swap, replacing ollama as LiteLLM's backend.
#
# Why llama-swap and not llama-server on its own: llama-server holds exactly one
# model per process, while ollama loaded and unloaded on demand. llama-swap is an
# OpenAI-compatible proxy that starts and stops a llama-server per requested model,
# which restores that behaviour on a single card. LiteLLM talks to llama-swap and
# never knows a swap happened.
#
# Why Vulkan and not SYCL: llama.cpp also has a SYCL backend (Intel oneAPI). It was
# ruled out while the VM's CPU was a masked qemu64 without AVX, which oneAPI needs (the
# same thing killed the earlier vLLM attempt). The CPU type is now `host`, so SYCL would
# run, but it is untested here - and on the image below Vulkan already streams weights
# at about half the card's 456 GB/s while generating, which is the healthy range.
#
# Why :vulkan and not :unified-vulkan (which this ran on until 2026-12-05): the unified
# image is Ubuntu 24.04 with Mesa 25.2.8, and its llama.cpp is built without the
# integer-dot shaders (the startup line reads "int dot: 0"). :vulkan is the official
# ghcr.io/ggml-org/llama.cpp:server-vulkan - Ubuntu 26.04, Mesa 26.2.4, "int dot: 1" -
# with llama-swap added. Measured on this card with llama-bench, Llama-3.2-3B Q4_K_M:
#   unified-vulkan  pp512 1990 t/s, tg128  46 t/s  (~20% of memory bandwidth)
#   vulkan          pp512 3960 t/s, tg128 122 t/s  (~55%)
# Most of that is the newer Mesa (tg 100 t/s with int dot disabled); the int-dot kernels
# add the rest, and llama.cpp routes Q6_K through them on Xe2. Mesa carries the Intel
# ICD (intel_icd.json), so this still needs no custom image. After bumping the image,
# check that the ggml_vulkan device line still says "int dot: 1".

# Image references stay inline in the container blocks below (not in locals) so that
# Renovate's terraform manager can find and update them.

locals {
  # Quants verified to exist in these repos. Each is pulled on first use by
  # llama-server's -hf flag and cached on the sd-models PVC (HF_HOME), so nothing has
  # to be staged by hand.
  # Sized for the 24 GB Arc Pro B60; llama-swap keeps one loaded at a time.
  llama_models = {
    # General chat / instructions. Dense 27B (Aug 2026); UD-Q4_K_XL is 16.35 GiB,
    # leaving room for 32K context. Reasoning left on the template default.
    "qwen3.8-27b" = {
      repo = "unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_XL"
      ctx  = 32768
      args = []
    }
    # Summarisation. Small and fast enough to chew through chat logs; Q6_K is
    # 6.95 GiB and near-lossless. Thinking is turned off: it only adds latency
    # and stray text to what should be a straight JSON answer.
    "qwen3.5-9b" = {
      repo = "unsloth/Qwen3.5-9B-GGUF:Q6_K"
      ctx  = 32768
      args = ["--reasoning off"]
    }
    # Qwen3.6 35B-A3B (Apr 2026): MoE with ~3B active parameters, so it generates far
    # faster than the dense 27B while carrying more total knowledge. UD-Q4_K_S is
    # 19.46 GiB; the XL/M quants (~20.7 GiB) leave too little of the 24 GB for KV cache
    # and compute buffers. 32K context is cheap here: only 10 of its 40 layers are
    # full attention (the rest Gated DeltaNet), so the KV cache is ~0.6 GiB.
    # Qwen4-35B-A3B (Dec 2026) was skipped: its smallest Q4 is ~32 GiB.
    # vision = true loads its projector (mmproj, 0.84 GiB) so it can read images,
    # e.g. the pictures in PDFs from the LiteLLM playground. The projector runs on
    # the GPU: with --no-mmproj-offload it ran on the node's 3 CPU cores and took
    # ~65 s per PDF page (vs a few seconds on the GPU). It brings this model to
    # ~20.3 GiB of weights, close to the larger quants that did not fit; if it
    # fails to load or runs out of memory on images, put --no-mmproj-offload back
    # in args (slow but small) or lower ctx.
    "qwen3.6-35b-a3b" = {
      repo   = "unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_S"
      ctx    = 32768
      args   = []
      vision = true
    }
    # Gemma 4 26B-A4B: MoE with ~4B active parameters per token, so it generates
    # much faster than the dense 27B on this card. UD-Q4_K_XL is 15.84 GiB. Used for
    # structured (JSON-schema) extraction over batches of articles; the 32K context
    # leaves headroom over the ~16K those prompts need.
    # vision = true keeps its projector (mmproj-F16, ~1 GB VRAM) so it can read
    # images: media-qc (../jellyfin/media_qc.tf) sends it movie frames to check for
    # watermarks.
    "gemma4-26b" = {
      repo   = "unsloth/gemma-4-26B-A4B-it-GGUF:UD-Q4_K_XL"
      ctx    = 32768
      args   = []
      vision = true
    }
  }

  # Image generation (the qwen-image-2.1-turbo model below): Qwen-Image 2.1 Turbo
  # (Sep 2026), an 8-step distill of Qwen-Image 2.1, with its Qwen3-VL text encoder
  # and VAE as recommended on the unsloth model card. ~13 GiB in total.
  sd_files = {
    diffusion = {
      name = "qwen-image-2.1-turbo-Q8_0.gguf"
      src  = "unsloth/Qwen-Image-2.1-Turbo-GGUF/resolve/main/qwen-image-2.1-turbo-Q8_0.gguf"
    }
    vae = {
      name = "qwen_image_2.1_vae_bf16.safetensors"
      src  = "unsloth/Qwen-Image-2.1-FP8/resolve/main/vae/qwen_image_2.1_vae_bf16.safetensors"
    }
    llm = {
      name = "Qwen3-VL-8B-Instruct-UD-Q4_K_XL.gguf"
      src  = "unsloth/Qwen3-VL-8B-Instruct-GGUF/resolve/main/Qwen3-VL-8B-Instruct-UD-Q4_K_XL.gguf"
    }
  }

  # Speech to text (the whisper-large-v3 model below), used by media-to-text. The full
  # large-v3 at 16-bit (2.9 GiB) rather than the turbo distill: it has the card to
  # itself while it runs, and turbo loses accuracy outside the big languages. Silero
  # VAD skips stretches without speech, where Whisper otherwise makes text up.
  whisper_files = {
    model = {
      name = "ggml-large-v3.bin"
      src  = "ggerganov/whisper.cpp/resolve/main/ggml-large-v3.bin"
    }
    vad = {
      name = "ggml-silero-v6.2.0.bin"
      src  = "ggml-org/whisper-vad/resolve/main/ggml-silero-v6.2.0.bin"
    }
  }

  # sd-server and whisper-server cannot pull from Hugging Face themselves (unlike
  # llama-server's -hf), so an init container fetches these onto the sd-models PVC if
  # they are not there yet. Re-runs are no-ops.
  sd_fetch_script = join("\n", concat(
    [for f in concat(values(local.sd_files), values(local.whisper_files)) : "[ -s /models/${f.name} ] || { curl -fL --retry 3 -o /models/${f.name}.part https://huggingface.co/${f.src} && mv /models/${f.name}.part /models/${f.name}; }"],
    # sd-server scans its model roots for LoRAs / upscalers when these are not
    # given; point them at empty dirs so it doesn't walk the filesystem.
    ["mkdir -p /models/loras /models/upscalers"],
  ))
}

# Node-local store for every model llama-swap serves: the qwen-image-2.1-turbo weights
# at the top level, and the chat GGUFs in the Hugging Face cache under huggingface/
# (HF_HOME). openebs-hostpath puts it in /var/openebs/local on the GPU node's SSD,
# which reads at ~1.5 GB/s against the ~117 MB/s of the NFS share the chat models
# used to load from - a 20 GB model now loads in ~15 s instead of ~3 min, on pod
# start and on every swap between models.
#
# The 20Gi request is nominal: hostpath volumes are not size-limited (the store holds
# ~75 GB as of 2026-12-05) and the storage class does not allow expansion, so the
# real limit is free space on the node's /var.
#
# Predates llama-swap hosting sd-server (it belonged to a standalone stable-diffusion
# deployment), hence the name/label.
resource "kubernetes_persistent_volume_claim_v1" "sd_models_pvc" {
  metadata {
    name      = "sd-models"
    namespace = kubernetes_namespace_v1.ollama.id
    labels = {
      app = "stable-diffusion"
    }
  }

  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "openebs-hostpath"
    resources {
      requests = {
        storage = "20Gi"
      }
    }
  }
}

resource "kubernetes_config_map_v1" "llama_swap_config" {
  metadata {
    name      = "llama-swap-config"
    namespace = kubernetes_namespace_v1.ollama.id
    labels = {
      app = "llama-swap"
    }
  }

  data = {
    # Built with yamlencode rather than a heredoc template: a %{for} directive
    # interacts badly with <<-EOT's dedent and silently produced model keys indented
    # deeper than their own children, which is invalid YAML. yamlencode cannot emit
    # malformed YAML.
    #
    # Schema follows llama-swap's own docker/config.example.yaml: top-level
    # healthCheckTimeout/logRequests, then a models map of proxy + cmd.
    #
    # No `ttl` key here on purpose - it is described in the README but appears in
    # neither shipped example, and an unrecognised key would stop llama-swap from
    # starting. The default swap-on-demand already unloads the previous model when a
    # different one is asked for, which is the behaviour that matters on one GPU.
    #
    # $${PORT} is escaped so Terraform leaves it for llama-swap to substitute.
    "config.yaml" = yamlencode({
      # A cold cache means the -hf download happens inside the health check window.
      healthCheckTimeout = 900
      logRequests        = true

      models = merge({
        for name, m in local.llama_models : name => {
          proxy = "http://127.0.0.1:$${PORT}"
          cmd = join(" ", concat([
            "llama-server",
            "--host 127.0.0.1",
            "--port $${PORT}",
            "-hf ${m.repo}",
            ],
            # These repos ship a vision projector that -hf would otherwise pull and
            # load. Only models marked vision = true get images, so the rest skip
            # the extra ~0.9 GB of VRAM.
            try(m.vision, false) ? [] : ["--no-mmproj"],
            [
              # Offload everything the card will take.
              "--n-gpu-layers 999",
              "--ctx-size ${m.ctx}",
              "--jinja",
          ], m.args))
        }
        }, {
        # Image generation runs here rather than as its own deployment so that
        # llama-swap is the single scheduler for the card. Its default routing runs
        # one model at a time, and the FIFO scheduler parks a request that would
        # evict a model still serving one until that model drains - so a chat and an
        # image request arriving together are served one after the other instead of
        # both trying to fit in VRAM. That is what lets the weights live on the GPU
        # (no --offload-to-cpu). sd-server is copied in by the copy-sd-server init
        # container (see below).
        "qwen-image-2.1-turbo" = {
          proxy = "http://127.0.0.1:$${PORT}"
          # sd-server has no /health; /v1/models answers once the model is loaded.
          checkEndpoint = "/v1/models"
          # sd-server serves its one model under this fixed id.
          useModelName = "sd-cpp-local"
          cmd = join(" ", [
            "sd-server",
            "--listen-ip 127.0.0.1",
            "--listen-port $${PORT}",
            "--diffusion-model /models/${local.sd_files.diffusion.name}",
            "--vae /models/${local.sd_files.vae.name}",
            "--llm /models/${local.sd_files.llm.name}",
            "--lora-model-dir /models/loras",
            "--hires-upscalers-dir /models/upscalers",
            # Turbo is distilled for 8 steps at CFG 1.
            "--steps 8",
            "--cfg-scale 1.0",
            "--sampling-method euler",
          ])
        }

        # Speech to text, on POST /v1/audio/transcriptions. Here for the same reason
        # as image generation: one scheduler for the card. whisper-server and its
        # libraries are copied in by the copy-whisper-server init container.
        "whisper-large-v3" = {
          proxy = "http://127.0.0.1:$${PORT}"
          # Its libggml is a different build from llama.cpp's in /app.
          env = ["LD_LIBRARY_PATH=/whisper.cpp"]
          cmd = join(" ", [
            "/whisper.cpp/whisper-server",
            "--host 127.0.0.1",
            "--port $${PORT}",
            "--inference-path /v1/audio/transcriptions",
            "--model /models/${local.whisper_files.model.name}",
            # Detect the language when a request does not name one (the default is en).
            "--language auto",
            "--vad",
            "--vad-model /models/${local.whisper_files.vad.name}",
            # Leave out non-speech tokens such as "(music)".
            "--suppress-nst",
            # Lines of up to 120 characters, cut between words. The server's default is
            # 60, cut anywhere, including in the middle of a word.
            "--split-on-word",
            "--max-len 120",
          ])
        }
    }) })
  }
}

resource "kubernetes_deployment_v1" "llama_swap" {
  metadata {
    name      = "llama-swap"
    namespace = kubernetes_namespace_v1.ollama.id
    labels = {
      app = "llama-swap"
    }
  }

  spec {
    replicas = 1

    # One GPU and one model cache volume; never run two copies at once.
    strategy {
      type = "Recreate"
    }

    selector {
      match_labels = {
        app = "llama-swap"
      }
    }

    template {
      metadata {
        labels = {
          app = "llama-swap"
        }
        annotations = {
          "checksum/config" = sha256(kubernetes_config_map_v1.llama_swap_config.data["config.yaml"])
        }
      }

      spec {
        affinity {
          node_affinity {
            required_during_scheduling_ignored_during_execution {
              node_selector_term {
                match_expressions {
                  key      = "intel.com/gpu.present"
                  operator = "In"
                  values   = ["true"]
                }
              }
            }
          }
        }

        # Stage the image-generation and speech-to-text weights; sd-server and
        # whisper-server cannot pull from Hugging Face themselves. Re-runs are no-ops.
        init_container {
          name    = "fetch-sd-models"
          image   = "curlimages/curl:8.24.0"
          command = ["/bin/sh", "-ec"]
          args    = [local.sd_fetch_script]

          volume_mount {
            name       = "sd-models"
            mount_path = "/models"
          }
        }

        # The binary behind the image's /app/sd-server stub. :vulkan ships
        # /app/sd-server only as a stub that execs /sd.cpp/bin/sd-server, so the
        # binary comes from the unified image that ran image generation here before.
        # It is built on Ubuntu 24.04 and needs only libc, libstdc++, libgomp and
        # libvulkan, all of which the 26.04 image has.
        init_container {
          name    = "copy-sd-server"
          image   = "ghcr.io/mostlygeek/llama-swap:unified-vulkan@sha256:c9a36be94259bf4c25ca2369bd6404d634fb87a750784e970bf0692206272853"
          command = ["cp", "/usr/local/bin/sd-server", "/sd.cpp/bin/sd-server"]

          volume_mount {
            name       = "sd-cpp"
            mount_path = "/sd.cpp/bin"
          }
        }

        # whisper.cpp for the whisper-large-v3 entry; :vulkan does not ship it. The
        # official image is Ubuntu 24.04, and these files need only libc, libstdc++,
        # libgomp and libvulkan from the 26.04 image they run in, so the GPU driver is
        # the same Mesa as for everything else. Pinned by digest: the tag moves.
        init_container {
          name    = "copy-whisper-server"
          image   = "ghcr.io/ggml-org/whisper.cpp:main-vulkan@sha256:5a84302b00f89203e736fd074491b85bc9abdb94057fac0dfe029cea4c9922dc"
          command = ["/bin/sh", "-ec"]
          args    = ["cp -a /usr/local/bin/whisper-server /usr/local/lib/libwhisper.so* /usr/local/lib/libggml*.so* /whisper.cpp/"]

          volume_mount {
            name       = "whisper-cpp"
            mount_path = "/whisper.cpp"
          }
        }

        container {
          name = "llama-swap"
          # llama-swap v279 on llama.cpp b13004. Pinned by digest: the :vulkan tag moves.
          image = "ghcr.io/mostlygeek/llama-swap:v279-vulkan-b13004@sha256:ffc32a1ec7866b296bd6388cbeaf8ac49f77cd8380d55664e99ab07e55699eba"

          # The image's entrypoint points -config at the example baked into /app;
          # use the mounted one instead.
          command = ["/app/llama-swap"]
          args    = ["-config", "/etc/llama-swap/config/config.yaml", "-watch-config"]

          # -hf downloads land in (and load from) the HF cache on the sd-models PVC.
          env {
            name  = "HF_HOME"
            value = "/models/huggingface"
          }

          port {
            name           = "http"
            container_port = 8080
          }

          resources {
            limits = {
              # Room for the 16 GiB 27B GGUF passing through host memory on load.
              memory             = "20Gi"
              "gpu.intel.com/xe" = 1
            }
            requests = {
              memory             = "8Gi"
              "gpu.intel.com/xe" = 1
            }
          }

          volume_mount {
            name       = "config"
            mount_path = "/etc/llama-swap/config"
          }
          volume_mount {
            name       = "sd-models"
            mount_path = "/models"
          }
          volume_mount {
            name       = "sd-cpp"
            mount_path = "/sd.cpp/bin"
            read_only  = true
          }
          volume_mount {
            name       = "whisper-cpp"
            mount_path = "/whisper.cpp"
            read_only  = true
          }
        }

        volume {
          name = "sd-cpp"
          empty_dir {}
        }

        volume {
          name = "whisper-cpp"
          empty_dir {}
        }

        volume {
          name = "sd-models"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.sd_models_pvc.metadata.0.name
          }
        }

        volume {
          name = "config"
          config_map {
            name = kubernetes_config_map_v1.llama_swap_config.metadata[0].name
          }
        }
      }
    }
  }
}

resource "kubernetes_service_v1" "llama_swap" {
  metadata {
    name      = "llama-swap"
    namespace = kubernetes_namespace_v1.ollama.id
  }

  spec {
    selector = {
      app = "llama-swap"
    }

    port {
      name        = "http"
      port        = 8080
      target_port = 8080
    }
  }
}
