# syntax=docker/dockerfile:1
# Toolbox: every CLI the scripts need, so the reviewer's host only needs Docker.
FROM alpine:3.23

ARG TARGETARCH
ARG KUBECTL_VERSION=v1.37.4
ARG HELM_VERSION=v4.3.3
ARG TERRAFORM_VERSION=1.17.3
ARG K6_VERSION=v2.4.0
ARG K3D_VERSION=v5.9.0

RUN apk add --no-cache bash curl jq git ca-certificates docker-cli unzip gettext

# TARGETARCH is set by BuildKit; fall back to the build host's arch for the legacy builder.
RUN set -eux; \
    ARCH="${TARGETARCH:-$(apk --print-arch | sed 's/x86_64/amd64/;s/aarch64/arm64/')}"; \
    cd /tmp; \
    curl -fsSLo /usr/local/bin/kubectl "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/${ARCH}/kubectl"; \
    curl -fsSL "https://get.helm.sh/helm-${HELM_VERSION}-linux-${ARCH}.tar.gz" | tar -xz; \
    mv "linux-${ARCH}/helm" /usr/local/bin/helm; \
    curl -fsSLo tf.zip "https://releases.hashicorp.com/terraform/${TERRAFORM_VERSION}/terraform_${TERRAFORM_VERSION}_linux_${ARCH}.zip"; \
    unzip -o tf.zip terraform -d /usr/local/bin; \
    curl -fsSL "https://github.com/grafana/k6/releases/download/${K6_VERSION}/k6-${K6_VERSION}-linux-${ARCH}.tar.gz" | tar -xz; \
    mv "k6-${K6_VERSION}-linux-${ARCH}/k6" /usr/local/bin/k6; \
    curl -fsSLo /usr/local/bin/k3d "https://github.com/k3d-io/k3d/releases/download/${K3D_VERSION}/k3d-linux-${ARCH}"; \
    chmod +x /usr/local/bin/*; \
    rm -rf /tmp/*; \
    kubectl version --client; helm version --short; terraform version; k6 version; k3d version

WORKDIR /work
