# Reproducible Ubuntu 24.04 container for validating DevBox tooling installation.
# Compatible with both Podman (local) and Docker (CI/local).
#
# Build (Podman): podman build -f Containerfile --build-arg INSTALL_CONFIG=full-install.yaml -t ubuntu-devbox-installer:local .
# Run   (Podman): podman run --rm -e SKIP_DOCKER_AUTOSTART=1 ubuntu-devbox-installer:local
# Build (Docker): docker build -f Containerfile --build-arg INSTALL_CONFIG=full-install.yaml -t ubuntu-devbox-installer:local .
# Run   (Docker): docker run --rm -e SKIP_DOCKER_AUTOSTART=1 ubuntu-devbox-installer:local

FROM docker.io/library/ubuntu:24.04

ARG INSTALL_CONFIG=full-install.yaml
ARG INSTALL_SECTIONS=""
ARG DEVBOX_USER=devbox

ENV DEBIAN_FRONTEND=noninteractive \
    TZ=UTC \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    INSTALL_CONFIG=${INSTALL_CONFIG}

# Install minimal base utilities present on Ubuntu WSL/VM images and create a
# realistic non-root user with passwordless sudo.
RUN apt-get update && \
    apt-get install -y --no-install-recommends \
        ca-certificates \
        curl \
        locales \
        procps \
        sudo \
        tzdata && \
    rm -rf /var/lib/apt/lists/* && \
    useradd -m -s /bin/bash "${DEVBOX_USER}" && \
    printf 'Defaults !use_pty\n%s ALL=(ALL) NOPASSWD:ALL\n' "${DEVBOX_USER}" > "/etc/sudoers.d/${DEVBOX_USER}" && \
    chmod 0440 "/etc/sudoers.d/${DEVBOX_USER}"

# Copy repository into the container
COPY --chown=${DEVBOX_USER}:${DEVBOX_USER} . /opt/ubuntu-devbox-installer
RUN chmod +x /opt/ubuntu-devbox-installer/src/install.sh \
             /opt/ubuntu-devbox-installer/src/tests/verify-container-versions.sh

USER ${DEVBOX_USER}
ENV USER=${DEVBOX_USER}
WORKDIR /home/${DEVBOX_USER}

# Execute the DevBox installer against the target profile
RUN set -e; \
    if [ -n "${INSTALL_SECTIONS}" ]; then \
        bash /opt/ubuntu-devbox-installer/src/install.sh \
            --config "${INSTALL_CONFIG}" \
            --sections "${INSTALL_SECTIONS}"; \
    else \
        bash /opt/ubuntu-devbox-installer/src/install.sh \
            --config "${INSTALL_CONFIG}"; \
    fi

# Default command echoes all installed tooling versions using their respective commands
CMD ["/opt/ubuntu-devbox-installer/src/tests/verify-container-versions.sh"]
