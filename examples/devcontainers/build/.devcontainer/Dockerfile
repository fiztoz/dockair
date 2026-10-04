FROM alpine:3.22 AS base
RUN apk add --no-cache bash curl libstdc++ \
    && addgroup -g 1000 developer \
    && adduser -D -u 1000 -G developer developer

FROM base AS development
ARG DOCKAIR_BUILD_ARG
COPY .devcontainer/input /usr/local/share/dockair-build-proof
RUN test "$DOCKAIR_BUILD_ARG" = build-arg-ok \
    && printf '%s' "$DOCKAIR_BUILD_ARG" > /usr/local/share/dockair-arg-proof

FROM base AS unused
RUN printf wrong-target > /usr/local/share/dockair-build-proof
