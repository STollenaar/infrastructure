locals {
  planespotter_timezone = "America/StJohns"

  # Receiver location: SSM /planes/location ("lat;lon;alt_m"), rendered into
  # Secret ultrafeeder-feeds as READSB_LAT/LON/ALT (ultrafeeder.tf).

  # This setup shares received aircraft with third parties, by two separate
  # routes:
  #
  #   - ULTRAFEEDER_CONFIG in ultrafeeder.tf: adsb + mlat uplinks to ten
  #     aggregators (adsb.fi, adsb.lol, airplanes.live, planespotters.net,
  #     theairtraffic, AVDelphi, hpradar, flyitalyadsb, adsbexchange, adsb.win).
  #   - feeders.tf: fr24 and piaware, which feed Flightradar24 and FlightAware
  #     off ultrafeeder's Beast output rather than through ULTRAFEEDER_CONFIG.
  #
  # The two are independent - emptying the feed list does not stop fr24/piaware,
  # and deleting those Deployments does not stop the uplinks.

  planespotter_sdr_gain = "auto"
  planespotter_sdr_ppm  = "0"
}

resource "kubernetes_namespace_v1" "planespotter" {
  metadata {
    name = "planespotter"
    labels = {
      app = "planespotter"
    }
  }
}