ARG BASE_IMAGE=myoung34/github-runner:ubuntu-noble
FROM ${BASE_IMAGE}
# Workflows written for GitHub-hosted runners call sudo.
RUN apt-get update \
    && apt-get install -y --no-install-recommends sudo \
    && rm -rf /var/lib/apt/lists/*
