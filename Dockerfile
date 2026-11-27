ARG BASE_IMAGE=myoung34/github-runner:ubuntu-noble
FROM ${BASE_IMAGE}
ARG PACKAGES=
# Workflows written for GitHub-hosted runners call sudo.
RUN apt-get update \
    && apt-get install -y --no-install-recommends sudo ${PACKAGES} \
    && rm -rf /var/lib/apt/lists/*
# Jobs run as root, but expect the home of GitHub-hosted runners, where
# actions/cache restores ~/...: Java takes user.home from /etc/passwd, not
# from $HOME.
RUN sed -i "s|^\(root:.*:\)/root:|\1/home/runner:|" /etc/passwd
