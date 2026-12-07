# syntax=docker/dockerfile:1
FROM rust:1-bookworm AS build
RUN apt-get update && apt-get install -y --no-install-recommends libsqlite3-dev libssl-dev pkg-config \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY Cargo.toml Cargo.lock ./
COPY src/ src/
RUN --mount=type=cache,target=/usr/local/cargo/registry \
    --mount=type=cache,target=/src/target \
    cargo build --locked --release --no-default-features --bin altus-sync-cli \
    && install -Dm755 target/release/altus-sync-cli /out/altus-sync-cli

FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates libsqlite3-0 libssl3 \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd --gid 10001 altus \
    && useradd --uid 10001 --gid 10001 --home-dir /var/lib/altus altus \
    && install -d -o altus -g altus -m 0700 /var/lib/altus /sync
COPY --from=build /out/altus-sync-cli /usr/local/bin/altus-sync-cli
ENV XDG_STATE_HOME=/var/lib/altus
WORKDIR /sync
USER 10001:10001
ENTRYPOINT ["altus-sync-cli"]
CMD ["run"]
