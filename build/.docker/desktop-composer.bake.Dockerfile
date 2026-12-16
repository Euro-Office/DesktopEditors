# ==============================================================================
# MODULE DOCKERFILE
# This file is not meant to be built standalone. It is consumed by the 
# docker-bake.hcl file in this monorepo.
# ==============================================================================

# The licence files, NOTICE and the combined MODIFICATIONS.txt for the Windows and macOS payload
FROM ubuntu:24.04 AS notices
    ARG COMPANY_NAME
    ARG PRODUCT_NAME
    ARG PRODUCT_VERSION
    ARG BUILD_NUMBER
    ARG BUILD_COMMITS
    # apt doesn't retry a 404 or a size mismatch, which a mirror server that
    # lags behind the index gives for a while: try again on a fresh index
    RUN for attempt in 1 2 3 4 5; do \
            apt-get update && \
            DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends make m4 && \
            break; \
            [ "$attempt" -lt 5 ] || exit 1; \
            sleep 60; \
        done && \
        rm -rf /var/lib/apt/lists/*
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
    COPY desktop-apps/package/ /src/desktop-apps/package/
    RUN make -C /src/desktop-apps/package notices NOTICES_DIR=/notices \
            COMPANY_NAME="${COMPANY_NAME}" PRODUCT_NAME="${PRODUCT_NAME}" \
            PRODUCT_VERSION="${PRODUCT_VERSION}" BUILD_NUMBER="${BUILD_NUMBER}" BUILD_COMMITS="${BUILD_COMMITS}"

FROM scratch AS desktop-common
    ARG BUILD_ROOT

    COPY --from=notices /notices/ /

    COPY --from=sdkjs-desktop ${BUILD_ROOT} /editors/
    # Desktop only loads the main editors, never the mobile ones
    COPY --from=web-apps --exclude=web-apps/apps/*/mobile ${BUILD_ROOT} /editors/

    COPY --from=desktop-js /app/loginpage/deploy/index.html /index.html
    COPY --from=desktop-js /app/loginpage/deploy/noconnect.html /editors/webext/noconnect.html

    COPY desktop-apps/common/converter/* /converter/
    # Cloud providers shown in the "Connect to cloud" dialog.
    COPY desktop-apps/common/loginpage/providers/nextcloud /providers/nextcloud
    COPY desktop-apps/common/loginpage/providers/opencloud /providers/opencloud
    COPY desktop-apps/common/templates /converter/templates

    COPY desktop-sdk/ChromiumBasedEditors/resources/ /editors/sdkjs/common/Images/

    COPY build/configs/core/DoctRenderer.config.desktop /converter/DoctRenderer.config
    
    COPY document-templates/new /converter/empty

    COPY dictionaries/ /dictionaries
    

    COPY core-fonts/opensans   /fonts
    COPY core-fonts/asana      /fonts/asana
    COPY core-fonts/caladea    /fonts/caladea
    COPY core-fonts/crosextra  /fonts/crosextra
    COPY core-fonts/openoffice /fonts/openoffice
    COPY core-fonts/ASC.ttf    /fonts/ASC.ttf

    # Create sdkjs-plugins dir in scratch image
    WORKDIR /editors/sdkjs-plugins
