ARG BASE_IMAGE=myoung34/github-runner:ubuntu-noble
FROM ${BASE_IMAGE}
ARG PACKAGES=
ARG APT_PROXY=
# Optional apt cache (apt-cacher-ng...), for the build and the jobs. Only
# http:// sources go through it: https:// ones are fetched directly.
RUN if [ -n "$APT_PROXY" ]; then \
        echo "Acquire::http::Proxy \"$APT_PROXY\";" >/etc/apt/apt.conf.d/01ghr-proxy; \
    else rm -f /etc/apt/apt.conf.d/01ghr-proxy; fi
# Workflows written for GitHub-hosted runners call sudo.
RUN apt-get update \
    && apt-get install -y --no-install-recommends sudo ${PACKAGES} \
    && rm -rf /var/lib/apt/lists/*
# Jobs run as root, but expect the home of GitHub-hosted runners, where
# actions/cache restores ~/...: Java takes user.home from /etc/passwd, not
# from $HOME.
RUN sed -i "s|^\(root:.*:\)/root:|\1/home/runner:|" /etc/passwd
