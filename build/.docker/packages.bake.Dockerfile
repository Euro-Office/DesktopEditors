# ==============================================================================
# MODULE DOCKERFILE
# This file is not meant to be built standalone. It is consumed by the 
# docker-bake.hcl files in the parent monorepos.
#
# REQUIRED CONTEXTS:
# - bundle: bundled builds 
# ==============================================================================

#### PACKAGE ####

FROM ubuntu:24.04 AS package

    ARG COMPANY_NAME
    ARG COMPANY_NAME_LOW
    ARG PRODUCT_NAME
    # Maintainer/Vendor of the .deb/.rpm. Defaults mirror desktop-apps/package/Makefile;
    # an empty ENV would override its ?= defaults, so these must not be blank.
    ARG PUBLISHER_NAME="Euro-Office"
    ARG PUBLISHER_URL="https://github.com/Euro-Office/DesktopEditors"
    ARG SUPPORT_MAIL=""
    ARG BRANDING_DIR
    ARG PRODUCT_VERSION
    ARG BUILD_NUMBER=0
    ARG BUILD_COMMITS
    ARG OUT_BASE="/build/package/out"
    ARG BUNDLE_BASE="/build/bundle"
    ARG OUT_DIR="${BUNDLE_BASE}/${COMPANY_NAME_LOW}/desktopeditors"

    ENV PRODUCT_VERSION=${PRODUCT_VERSION}
    ENV COMPANY_NAME=${COMPANY_NAME}
    ENV PRODUCT_NAME=${PRODUCT_NAME}
    ENV PUBLISHER_NAME=${PUBLISHER_NAME}
    ENV PUBLISHER_URL=${PUBLISHER_URL}
    ENV SUPPORT_MAIL=${SUPPORT_MAIL}
    ENV BUILD_NUMBER=${BUILD_NUMBER}
    ENV OUT_BASE=${OUT_BASE}
    ENV BUNDLE_BASE=${BUNDLE_BASE}
    ENV OUT_DIR=${OUT_DIR}

    # apt doesn't retry a 404 or a size mismatch, which a mirror server that
    # lags behind the index gives for a while: try again on a fresh index
    RUN for attempt in 1 2 3 4 5; do \
            apt-get update && \
            DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
                devscripts dpkg-dev build-essential fakeroot debhelper \
                rpm m4 curl ca-certificates gnupg symlinks && \
            curl -fsSL https://deb.nodesource.com/setup_20.x | bash - && \
            apt-get install -y nodejs && \
            npm install -g @yao-pkg/pkg && \
            break; \
            [ "$attempt" -lt 5 ] || exit 1; \
            sleep 60; \
        done && \
        rm -rf /var/lib/apt/lists/*

    #Build files
    COPY --from=desktop-linux /desktopeditors ${OUT_DIR}/

    # Upstream packaging repo
    COPY desktop-apps/package/ /desktop-editors-package/

    # Records combined into the packaged MODIFICATIONS.txt, core's third-party list for 3DPARTYLICENSE and its CEF pin for NOTICE
    COPY MODIFICATIONS.txt /src/
    COPY core/MODIFICATIONS.txt /src/core/
    COPY core/3DPARTY.md /src/core/
    COPY core/LICENSES/ /src/core/LICENSES/
    COPY core/Common/3dParty/cef/nc-build.py /src/core/Common/3dParty/cef/
    COPY core/Common/3dParty/qt/nc-build.py /src/core/Common/3dParty/qt/
    COPY sdkjs/MODIFICATIONS.txt /src/sdkjs/
    COPY web-apps/MODIFICATIONS.txt /src/web-apps/
    COPY sdkjs-forms/MODIFICATIONS.txt /src/sdkjs-forms/
    COPY desktop-sdk/MODIFICATIONS.txt /src/desktop-sdk/
    COPY desktop-apps/MODIFICATIONS.txt /src/desktop-apps/

    ### Branding
    COPY --from=brand-icons /[d]esktop-apps/package/ /desktop-editors-package/
    ###

    RUN cd desktop-editors-package && \
        mkdir -p ${OUT_BASE} && \
        ln -s ${BUNDLE_BASE} ${OUT_BASE}/linux_64  && \
        ln -s ${BUNDLE_BASE} ${OUT_BASE}/linux_arm64 && \
        make deb rpm tar \
            BRANDING_DIR="." \
            BUILD_OUTPUT_DIR="${OUT_BASE}" \
            SOURCE_ROOT=/src \
            PRODUCT_VERSION="${PRODUCT_VERSION}" \
            PACKAGE_EDITION=opensource \
            BUILD_NUMBER="${BUILD_NUMBER}" \
            BUILD_COMMITS="${BUILD_COMMITS}"

    RUN mkdir -p /packages && \
        find /desktop-editors-package/deb -name "*.deb"    -exec cp -v {} /packages/ \;  && \
        find /desktop-editors-package/rpm -name "*.rpm"    -exec cp -v {} /packages/ \;  && \
        find /desktop-editors-package/tar -name "*.tar.xz" -exec cp -v {} /packages/ \;

#### PACKAGES OUTPUT ####
# Scratch stage so `docker build --target packages -o <dir>` extracts only
# the finished .deb and .rpm files.
FROM scratch AS packages
    COPY --from=package /packages/ /