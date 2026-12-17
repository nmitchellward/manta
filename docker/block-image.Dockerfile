# SPDX-FileCopyrightText: Manta contributors
#
# SPDX-License-Identifier: Apache-2.0

# The image a block's flow run actually executes in, built in two stages, with a
# side stage that builds its solver.
#
# Stage 1, `bare`: one block environment, as an image — playbook-library plus
# the dependencies the blocks of that environment need, and nothing else. No
# Prefect, no orchestration code. This is exactly the environment an outside
# block author writes and tests against, so passing their suite here means
# passing in Manta.
#
# Stage 2, `block-prefect-runtime`: a thin layer on top adding Prefect and
# `runner`. Named for what it specifically is — the Prefect-flavored runtime a
# block executes under, not "the" runtime a block needs in general; `playbook`
# itself has no opinion about Prefect at all, and a caller using
# `LocalBlockRunner` directly needs none of this. One throwaway container per
# block step of a playbook run is started from it by the docker work pool's
# worker; those containers are siblings of the compose stack (they won't
# appear in `docker compose ps`), joined to its network so they can reach
# seaweedfs, and removed when they finish.
#
# Side stage, `solver`: HiGHS built from source with docker/patient-solver/patience.patch,
# so that HiPO does not give up on a large model that still improves (see
# docker/README.md). `block-prefect-runtime` uses it in place of the conda-forge build.
#
# Why it cannot simply be `bare`: a Prefect worker never marks a flow run
# COMPLETED itself — it only reports CRASHED on a non-zero exit. The terminal
# state and the result are reported by the Prefect engine running *inside* the
# container. A `bare` container would run the block correctly, exit 0, and
# leave the flow run PENDING forever.
#
# Only one stage is ever compose-managed (see `block-image-builder-pypsa` in
# compose-dev-services.yaml, which builds `block-prefect-runtime` and tags it
# as MANTA_BLOCK_PREFECT_RUNTIME_IMAGE_PYPSA): `bare` exists so the split above
# is real and testable, not so anyone builds and runs it on its own. Reach it
# directly with `docker build --target bare` if you ever need to.
#
# TODO(post-MVP): this whole file — not just the runtime image-name mapping in
# `runner.config.exec_image` — is a build-time shortcut that couples Manta's
# own repo to one specific block library (`playbook-library`, hardcoded below).
# Once `playbook` is published and playbook-library is extracted to its own
# repo, the `bare` stage belongs there: the library should build and publish
# its own bare image, and this file should only build `block-prefect-runtime`,
# `FROM` whatever the library publishes. Not done now because `playbook` isn't
# published yet — `bare` still needs playbook's source copied in alongside
# playbook-library's, so the two can't really be built independently until
# that changes.
#
# Built from the repo root (see compose-dev-services.yaml), with the repo-root
# .dockerignore keeping the context down to the packages copied below.

FROM ghcr.io/prefix-dev/pixi:0.83.0-bookworm-slim AS bare

ARG ENV_NAME=pypsa

WORKDIR /opt/manta

COPY playbook ./playbook
COPY playbook-library ./playbook-library

# One environment of playbook-library's pixi.toml, so the image carries exactly
# what `pixi run -e <env>` tests against. git fetches its git dependencies.
RUN apt-get update \
    && apt-get install -y --no-install-recommends git ca-certificates \
    && rm -rf /var/lib/apt/lists/* \
    && mkdir -p /root/.aws \
    && printf '[default]\n' > /root/.aws/config \
    && pixi install --manifest-path playbook-library/pixi.toml --locked -e ${ENV_NAME}

ENV PATH=/opt/manta/playbook-library/.pixi/envs/${ENV_NAME}/bin:${PATH}
# Used by the block catalogue and error messages, not for dependency resolution.
ENV MANTA_ENV=${ENV_NAME}

# datarecord runs `INSTALL httpfs` for s3:// stores, which is a no-op once the
# extension is cached here. Without it, every throwaway block container downloads it.
RUN python -c "import duckdb; duckdb.execute('INSTALL httpfs')"

FROM bare AS solver

COPY --from=ghcr.io/astral-sh/uv:0.11.18 /uv /usr/local/bin/uv

# The release that playbook-library's pixi.lock has, at its commit. The build fails if
# the two versions differ.
ARG HIGHS_VERSION=1.16.0
ARG HIGHS_COMMIT=f3f113d230429a8c0014b12ab0dd1a3847e58c55

COPY docker/patient-solver/patience.patch /tmp/patience.patch

# The rpath makes the solver load the C++ library of the block environment, which is
# newer than that of the base image.
RUN apt-get update \
    && apt-get install -y --no-install-recommends build-essential patchelf zlib1g-dev \
    && python -c "import importlib.metadata as m; assert m.version('highspy') == '${HIGHS_VERSION}', 'update HIGHS_VERSION and HIGHS_COMMIT'" \
    && git clone --depth 1 --branch "v${HIGHS_VERSION}" https://github.com/ERGO-Code/HiGHS.git /src \
    && cd /src \
    && test "$(git rev-parse HEAD)" = "${HIGHS_COMMIT}" \
    && git apply --unidiff-zero /tmp/patience.patch \
    && uv build --wheel --python "$(command -v python)" -o /wheel . \
    && python -m zipfile -e /wheel/*.whl /solver \
    && patchelf --set-rpath '$ORIGIN/../../..' /solver/highspy/_core*.so

FROM bare AS block-prefect-runtime

COPY --from=solver /solver/highspy /tmp/highspy
RUN cp -r /tmp/highspy/. "$(python -c 'import importlib.util as u; print(u.find_spec("highspy").submodule_search_locations[0])')/" \
    && rm -r /tmp/highspy \
    && python -c "import highspy, pypsa"

# How many very small steps in a row HiPO takes before it hands over to the much slower
# IPX. HiGHS releases use 5.
ENV HIPO_MAX_BAD_ITER=300

COPY --from=ghcr.io/astral-sh/uv:0.11.18 /uv /usr/local/bin/uv

# Matches CODE_PATH in runner.deploy: the deployment points Prefect at a
# directory the container already has, so starting a flow run is a `cd` rather
# than a copy.
WORKDIR /app

COPY runner ./runner

# Into the block environment from `bare`, which playbook-library's pixi.toml knows
# nothing about. The `docker` extra is deliberately absent: nothing here talks to
# the Docker daemon.
RUN uv pip install --no-cache --no-sources --python "$(command -v python)" ./runner
