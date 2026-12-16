terraform {
  required_providers {
    cosign     = { source = "chainguard-dev/cosign", version = "0.5.23" }
    apko       = { source = "chainguard-dev/apko", version = "1.2.32" }
    oci        = { source = "chainguard-dev/oci", version = "0.5.0" }
    chainguard = { source = "chainguard-dev/chainguard", version = "0.6.6" }
  }
}
