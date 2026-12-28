# cn-torvm — the unkernel page (https://github.com/pithings/unkernel) for the
# Tor VM, built from one pinned release with its kernel and images baked in,
# so the running page loads nothing from anyone else's servers.
#
# Against the Home LAN VM's build: NO guest GL and NO guest Vulkan (KW_GL=0,
# KW_VK=0: web content in the VM gets no path to the operator's GPU), the
# edits of patch.mjs (every other bridge closed), and the Tor Browser tile
# with the Tor Browser signing key fetched here and its fingerprint asserted.
#
# Pins: the release tag and commit are build args set in docker-compose.yml;
# assets.sha256 holds the release assets' digests. scripts/upgrade.sh moves
# them together.
ARG NODE_IMAGE=node:24-bookworm-slim

FROM ${NODE_IMAGE} AS build
ARG UNKERNEL_TAG
ARG UNKERNEL_COMMIT
ENV COREPACK_ENABLE_DOWNLOAD_PROMPT=0 CI=1
RUN apt-get update \
 && apt-get install -y --no-install-recommends git curl ca-certificates gnupg \
 && rm -rf /var/lib/apt/lists/* \
 && corepack enable
WORKDIR /src
RUN git clone --quiet --depth 1 --branch "$UNKERNEL_TAG" https://github.com/pithings/unkernel.git . \
 && [ "$(git rev-parse HEAD)" = "$UNKERNEL_COMMIT" ] \
 || { echo "tag $UNKERNEL_TAG is not commit $UNKERNEL_COMMIT"; exit 1; }

COPY assets.sha256 /assets/
RUN cd /assets && mkdir distros \
 && for f in unkernel.wasm distros/debian.erofs distros/alpine.erofs distros/distros.json; do \
      curl -fsSL --retry 5 -o "$f" \
        "https://github.com/pithings/unkernel/releases/download/$UNKERNEL_TAG/${f##*/}" || exit 1; \
    done \
 && sha256sum -c assets.sha256

RUN pnpm install --frozen-lockfile

# The Tor Browser Developers signing key, from torproject.org's Web Key
# Directory. The build stops unless it is the key with this fingerprint
# (https://support.torproject.org/tbb/how-to-verify-signature/). Signing
# subkeys rotate: every rebuild of this image refreshes the keyring.
ARG TB_KEY_FPR=EF6E286DDA85EA2A4BA7DE684E2C6E8793298290
RUN export GNUPGHOME=/tmp/gnupg && mkdir -m 700 "$GNUPGHOME" \
 && curl -fsSL --retry 5 -o /tmp/tb.key \
      https://openpgpkey.torproject.org/.well-known/openpgpkey/torproject.org/hu/kounek7zrdx745qydx6p59t9mqjpuhdf \
 && gpg --batch --quiet --import /tmp/tb.key \
 && gpg --batch --with-colons --fingerprint "$TB_KEY_FPR" | grep -q "^fpr:::::::::$TB_KEY_FPR:" \
 || { echo "the key from torproject.org is not $TB_KEY_FPR"; exit 1; }
RUN export GNUPGHOME=/tmp/gnupg && gpg --batch --output /tmp/tor.keyring --export "0x$TB_KEY_FPR" && test -s /tmp/tor.keyring

# The stack's app and the edits (patch.mjs fails the build when upstream
# moved under one of them).
ARG TB_SOCKS_ADDR=192.0.2.1
COPY app/ web/src/apps/tor/
COPY patch.mjs /patch.mjs
RUN base64 -w0 /tmp/tor.keyring > web/src/apps/tor/guest/tor.keyring.b64 \
 && sed -i "s/@TB_SOCKS_ADDR@/$TB_SOCKS_ADDR/g" web/src/apps/tor/guest/torbrowser.sh \
 && ! grep -q '@TB_SOCKS_ADDR@' web/src/apps/tor/guest/torbrowser.sh \
 && node /patch.mjs

# KW_KERNEL/KW_DISTROS: the "local build" path of web/scripts/kernel.ts, so
# nothing is fetched from upstream's release mirror at run time. KW_GL=0 and
# KW_VK=0: a page without the GL renderer and the Vulkan translator. KW_WISP:
# the page's only Wisp server is this origin's /wisp/.
ENV KW_KERNEL=/assets/unkernel.wasm KW_DISTROS=/assets/distros KW_GL=0 KW_VK=0 KW_WISP=/wisp/
RUN pnpm -C web build

FROM ${NODE_IMAGE}
ARG UNKERNEL_TAG
LABEL org.opencontainers.image.source="https://github.com/pithings/unkernel" \
      org.opencontainers.image.version="${UNKERNEL_TAG}"
WORKDIR /app
COPY --from=build /src/web/.output ./.output
COPY --from=build /src/LICENSE /src/LICENSE-MIT /src/THIRD-PARTY.md ./
ENV NODE_ENV=production HOST=0.0.0.0 PORT=3000 UNKERNEL_TAG=${UNKERNEL_TAG}
USER node
CMD ["node", ".output/server/index.mjs"]
