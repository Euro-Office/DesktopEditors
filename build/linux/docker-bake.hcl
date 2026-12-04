# docker-bake.hcl

variable "GIT_COMMIT" {
  default = ""
} 

variable "REGISTRY" {
  default = "ghcr.io/euro-office"
}

variable "TAG" {
  default = "latest"
}

variable "PRODUCT_VERSION" {
  default = "9.3.1"
}

variable "BUILD_NUMBER" {
  default = "dev.0"
}


# The prebuilt core, see fetch-core.sh; empty to build core
variable "CORE_PACKAGE" {
  default = "./core-package"
}

variable "BUILD_ROOT" {
  default = "/package"
}

variable "NUGET_CACHE" {
  default = "local"
  validation {
    condition     = contains(["local", "remote"], NUGET_CACHE)
    error_message = "NUGET_CACHE must be 'local' or 'remote'."
  }
}

variable "NUGET_SOURCE_PATH" {
  default = "/nuget-cache"
}

variable "CACHE_BUST" {
  default = "1"
}

variable "BRANDING_DIR" {
  default = "."
}

variable "COMPANY_NAME" {
  default = "Euro-Office"
}

variable "COMPANY_NAME_LOW" {
  default = regex_replace(lower(COMPANY_NAME), "\\s+", "-")
}

variable "PRODUCT_NAME" {
  default = "Desktop Editors"
}

# Maintainer/Vendor written into the .deb/.rpm metadata.
variable "PUBLISHER_NAME" {
  default = "Euro-Office"
}

variable "PUBLISHER_URL" {
  default = "https://github.com/Euro-Office/DesktopEditors"
}

variable "SUPPORT_MAIL" {
  default = ""
}

# "DesktopEditors=<sha> core=<sha> ...", named in NOTICE; empty for local builds
variable "BUILD_COMMITS" {
  default = ""
}

# ──────────────────────────────────────────────
# BUILD GROUPS
# ──────────────────────────────────────────────

group "default" {
  targets = ["packages"]
}


# ──────────────────────────────────────────────
# SHARED ARGS (inherited by all targets)
# ──────────────────────────────────────────────

target "_common" {
  args = {
    PRODUCT_VERSION     = "${PRODUCT_VERSION}"
    BUILD_NUMBER        = "${BUILD_NUMBER}"
    BUILD_ROOT          = "${BUILD_ROOT}"
    NUGET_CACHE         = "${NUGET_CACHE}"
    CACHE_BUST          = "${CACHE_BUST}"
    BRANDING_DIR        = "${BRANDING_DIR}"
    PRODUCT_NAME        = "${PRODUCT_NAME}"
    COMPANY_NAME        = "${COMPANY_NAME}"
    COMPANY_NAME_LOW    = "${COMPANY_NAME_LOW}"
  }
}

# ──────────────────────────────────────────────
# DEPENDENCY TARGETS
# ──────────────────────────────────────────────

target "brand-icons" {
  ## dummy image that contains no brand,
  ## so default brand is applied implicitly.
  ## needs workdir as scratch is otherwise 
  ## non-existent
  dockerfile-inline = "FROM scratch\nWORKDIR /keep"
}

target "core-base" {
  inherits   = ["_common"]
  args = {
    PRODUCT = "desktop"
  }
  context    = "../.."
  dockerfile = "./core/.docker/core.bake.Dockerfile"
  target     = "core-base"
  tags       = ["${REGISTRY}/core-base:${TAG}"]
  cache-from = ["type=local,src=./.docker-cache/${REGISTRY}/core-base"]
  cache-to   = ["type=local,dest=./.docker-cache/${REGISTRY}/core-base,mode=max"]
}

# ──────────────────────────────────────────────
# BUILD TARGET
# ──────────────────────────────────────────────

target "desktop-linux" {
  inherits   = ["_common"]
  context    = "../.."
  dockerfile = "./desktop-apps/.docker/desktop-apps.bake.Dockerfile"
  target     = "desktop-linux"
  tags       = ["${REGISTRY}/desktop-linux:${TAG}"]
  contexts = {
    desktop-common  = "oci-layout://../deploy/common:${TAG}"
    core-base       = "target:core-base"
    brand-icons   = "target:brand-icons"
    core-package    = "${CORE_PACKAGE}"
  }
  cache-from = ["type=local,src=./.docker-cache/${REGISTRY}/desktop-linux"]
  cache-to   = ["type=local,dest=./.docker-cache/${REGISTRY}/desktop-linux,mode=max"]
}

# ──────────────────────────────────────────────
# EXPORT TARGET
# ──────────────────────────────────────────────

target "packages" {
  inherits   = ["_common"]
  context    = "../.."
  dockerfile = "./build/.docker/packages.bake.Dockerfile"
  target     = "packages"       # points to the FROM scratch stage
  tags       = ["${REGISTRY}/packages:${TAG}"]
  # Only the packaging step reads these, so they stay out of _common and
  # don't invalidate the compile targets' cache.
  args = {
    PUBLISHER_NAME = "${PUBLISHER_NAME}"
    PUBLISHER_URL  = "${PUBLISHER_URL}"
    SUPPORT_MAIL   = "${SUPPORT_MAIL}"
    BUILD_COMMITS  = "${BUILD_COMMITS}"
  }
  contexts = {
    desktop-linux = "target:desktop-linux"
    brand-icons   = "target:brand-icons"
  }

  # Export the filesystem directly to a local directory instead of an image
  output = ["type=local,dest=./deploy/packages"]

  cache-from = ["type=local,src=./.docker-cache/${REGISTRY}/packages"]  # reuses builder cache
}

# ──────────────────────────────────────────────
# APP-ONLY EXPORT TARGET (no packaging)
# ──────────────────────────────────────────────

### Exports only the runnable app tree (/desktopeditors) for local testing.
### A tarball, because the local directory exporter can stall on the large
### libcef.so; build.sh --no-package unpacks it to ./deploy/desktopeditors.
target "desktop-app" {
  dockerfile-inline = "FROM scratch\nCOPY --from=desktop-linux /desktopeditors /\n"
  contexts = {
    desktop-linux = "target:desktop-linux"
  }

  output = ["type=tar,dest=./deploy/desktopeditors.tar"]
}