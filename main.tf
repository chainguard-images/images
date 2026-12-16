terraform {
  required_version = ">= 1.4, < 1.18"
  required_providers {
    apko       = { source = "chainguard-dev/apko", version = "1.2.32" }
    oci        = { source = "chainguard-dev/oci", version = "0.5.0" }
    cosign     = { source = "chainguard-dev/cosign", version = "0.5.23" }
    chainguard = { source = "chainguard-dev/chainguard", version = "0.6.6" }
  }

  backend "inmem" {}
}

variable "target_repository" {
  type        = string
  description = "Root registry for image publication."
}

variable "image_name" {
  type        = string
  description = "Image directory name to build. Must have a locked_config.json in images/<image_name>/."
}

variable "skip-tagging" {
  type        = bool
  default     = false
  description = "Whether to skip tagging after builds."
}

variable "archs" {
  type        = list(string)
  default     = ["x86_64", "aarch64"]
  description = "The architectures to build for. If empty, defaults to x86_64 and aarch64."
}

variable "extra_keyring" {
  type        = list(string)
  default     = []
  description = "Extra keyrings to use when finding packages."
}

// Mirrors the publisher variable
variable "check-sbom" {
  type        = bool
  default     = true
  description = "Whether to run the NTIA conformance checker over the images we produce prior to attesting the SBOMs. Can be overridden per-image via lock-release.config.json."
}

provider "apko" {
  default_archs = var.archs
  extra_keyring = var.extra_keyring

  size_limits = {
    apk_control_max_size            = -1
    apk_data_max_size               = -1
    apk_index_decompressed_max_size = -1
    http_response_max_size          = -1
  }
}

// Sign and attest with both legacy .sig/.att tags and cosign v3 bundle
// referrers. The apko publisher module sets no signature_format, so this
// default covers every image in the public catalog. use_rekor_v2 is
// provider-level only and applies to the bundle half of "both".
provider "cosign" {
  default_attestation_entry_type = "dsse"
  default_signature_format       = "both"
  use_rekor_v2                   = true
}

locals {
  lock  = jsondecode(file("${path.module}/images/${var.image_name}/locked_config.json"))
  locks = local.lock.imageLocks

  // Only entries that have a populated devConfigs map.
  dev_locks = { for k, v in local.locks : k => v if can(v.devConfigs) && length(v.devConfigs) > 0 }

  // Some images split across multiple imageLocks entries that publish to a
  // single repo (e.g. git-public + git-root-public both target public/git).
  // Required for 1 tagger per repo.
  module_keys_by_repo = {
    for repo in distinct([for k, v in local.locks : v.repo]) :
    repo => [for k, v in local.locks : k if v.repo == repo]
  }

  // One metadata writer per repo (first lock key) so each repo syncs once;
  // avoids double-writes on multi-lock repos (git, php).
  metadata_writer_keys = toset([
    for repo, keys in local.module_keys_by_repo : keys[0]
    if fileexists("${path.module}/images/${var.image_name}/README.md")
  ])

  // Optional per-image overrides.
  // If images/<name>/lock-release.config.json exists,
  // its fields override the defaults below.
  // The file can set "check_sbom" (bool) and "reproduce_timeout" (seconds).
  overrides_path    = "${path.module}/images/${var.image_name}/lock-release.config.json"
  overrides         = jsondecode(fileexists(local.overrides_path) ? file(local.overrides_path) : "{}")
  check_sbom        = try(local.overrides.check_sbom, var.check-sbom)
  reproduce_timeout = try(local.overrides.reproduce_timeout, 600)
}

module "build" {
  for_each = local.locks
  source   = "./tflib/publisher"

  // configs["index"] is a JSON string of {"config": {<apko config>}}.
  // We decode to extract the inner config object, then re-encode as JSON
  // (valid YAML) for the publisher's yamldecode() call.
  config = jsonencode(jsondecode(each.value.configs["index"]).config)

  target_repository = "${var.target_repository}/${split("/", each.value.repo)[1]}"
  name              = split("/", each.value.repo)[1]
  metadata_dir      = var.image_name
  main_package      = ""
  build-dev         = false
  update-repo       = contains(local.metadata_writer_keys, each.key)
  check-sbom        = local.check_sbom
  reproduce_timeout = local.reproduce_timeout
}

// Only builds if devConfigs are populated in the lock file.
module "build-dev" {
  for_each = local.dev_locks
  source   = "./tflib/publisher"

  config = jsonencode(jsondecode(each.value.devConfigs["index"]).config)

  target_repository = "${var.target_repository}/${split("/", each.value.repo)[1]}"
  name              = split("/", each.value.repo)[1]
  main_package      = ""
  build-dev         = false
  update-repo       = false
  check-sbom        = local.check_sbom
  reproduce_timeout = local.reproduce_timeout
}

// Single tagger merges both base and dev tags including all variants.
module "tagger" {
  for_each = var.skip-tagging ? {} : local.module_keys_by_repo
  source   = "./tflib/tagger"
  tags = merge(concat(
    [for k in each.value : { for tag in local.locks[k].tags : tag => module.build[k].image_ref }],
    [for k in each.value : { for tag in local.locks[k].tags : "${tag}-dev" => module.build-dev[k].image_ref } if contains(keys(local.dev_locks), k)],
  )...)
}
