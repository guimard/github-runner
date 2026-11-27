ARG BASE_IMAGE=myoung34/github-runner:ubuntu-noble
FROM ${BASE_IMAGE}
ARG PACKAGES=
# Workflows written for GitHub-hosted runners call sudo.
RUN apt-get update \
    && apt-get install -y --no-install-recommends sudo ${PACKAGES} \
    && rm -rf /var/lib/apt/lists/*
