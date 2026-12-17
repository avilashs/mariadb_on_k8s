# The installer the catalog runs in Jobs: the platform's charts, helmfiles and scripts with helm, helmfile, kubectl and
# yq (the pinned binaries of .bin/, copied in), on a small base that has bash and coreutils. Built by
# hack/build-installer.sh. The base is a build argument: any image with bash, coreutils and curl works.
ARG BASE_IMAGE=quay.io/fedora/fedora-minimal:41
FROM ${BASE_IMAGE}
RUN useradd --uid 10001 --create-home --shell /bin/bash dbaas
COPY --chown=10001 opt/dbaas /opt/dbaas
ENV HOME=/home/dbaas PATH=/opt/dbaas/.bin:/usr/local/bin:/usr/bin
USER 10001
WORKDIR /opt/dbaas
