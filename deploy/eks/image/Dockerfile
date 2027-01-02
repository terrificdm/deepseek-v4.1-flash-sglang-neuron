# syntax=docker/dockerfile:1
# The DeepSeek-V4.1-Flash-1214 1P1D serving image: the Neuron SDK 2.34.0 torch-neuronx DLC (pinned by digest) plus the
# software of this tutorial's README Step 3 and layer 1 (qingzwang/sglang-neuron 6b157ec with patches/layer1), at the
# pins of config/versions.env and the paths of scripts/common.sh (DSV41_ROOT=/mnt/nvme/dsv41). No model weights and no
# node-local data (weight cache, decode stores, compile caches) are in the image, and the build adds no credentials;
# third-party packages bring their own test material (deploy/eks/README.md, What was validated, item 7).
#
# Build with deploy/eks/image/build_push.sh, which makes the build context from the repository's committed files:
#   context/
#     tutorial/        git archive of this repository (config/, scripts/, patches/, requirements/, LICENSE, NOTICE, ...)
#     setup_image.sh   this directory's setup script
#
# Neuron 2.34.1 DLCs exist (torch-neuronx:2.14.3.1-neuronx-py314-sdk2.34.1-ubuntu26.04); this image stays on 2.34.0,
# the SDK the deployment was validated with (the DLAMI of README "Prerequisites" and the nodes' driver).
ARG BASE_IMAGE=public.ecr.aws/neuron/torch-neuronx@sha256:b348b5ff5df62eba946f671e7ffd298fd0fd5ae34862529208854aeb4b5a12a8

FROM ${BASE_IMAGE}
ARG BASE_IMAGE
ARG TUTORIAL_COMMIT=unknown
# must start with /mnt/nvme/dsv41 (scripts/common.sh); the pods mount node-local data below it (deploy/eks/image/README.md)
ARG DSV41_ROOT=/mnt/nvme/dsv41
ENV DSV41_ROOT=${DSV41_ROOT}

COPY tutorial/ /opt/dsv41-tutorial/
COPY --chmod=755 setup_image.sh /opt/dsv41-image/setup_image.sh

# one layer per phase, so a failed later phase does not repeat the downloads of the earlier ones
RUN bash /opt/dsv41-image/setup_image.sh sources
RUN bash /opt/dsv41-image/setup_image.sh venv && rm -rf /root/.cache
RUN bash /opt/dsv41-image/setup_image.sh kernels && rm -rf /root/.cache
RUN BASE_IMAGE=${BASE_IMAGE} TUTORIAL_COMMIT=${TUTORIAL_COMMIT} bash /opt/dsv41-image/setup_image.sh finish \
 && rm -rf /root/.cache

ENV SGLANG_PLATFORM=neuron
WORKDIR /opt/dsv41-tutorial
# the DLC's entrypoint (a SageMaker hostname workaround) and its health check (port 8080) do not apply here; the pods
# name their own command and probes
ENTRYPOINT []
CMD ["/bin/bash"]
HEALTHCHECK NONE

LABEL org.opencontainers.image.title="dsv41-sglang-neuron" \
      org.opencontainers.image.description="DeepSeek-V4.1-Flash-1214 1P1D on trn2: SGLang-neuron 6b157ec + layer 1 on the Neuron SDK 2.34.0 torch-neuronx DLC" \
      org.opencontainers.image.revision="${TUTORIAL_COMMIT}" \
      org.opencontainers.image.base.name="${BASE_IMAGE}" \
      com.amazonaws.neuron.sdk="2.34.0"
