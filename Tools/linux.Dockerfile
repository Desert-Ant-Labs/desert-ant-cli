# The Linux build image for Tools/linux, CI, and the release: the Swift image the
# release builds in, plus what Tools/check, Tools/package, and the tests need. Jammy's
# glibc 2.35 is the binary's floor. ffmpeg is here for the media tests; the binary
# only looks for it at run time.
FROM swift:6.2-jammy
RUN apt-get update -qq \
 && apt-get install -y -qq --no-install-recommends \
      git curl ca-certificates python3 qpdf binutils file ffmpeg make xz-utils \
      libcurl4-openssl-dev libssl-dev libxml2-dev zlib1g-dev \
 && rm -rf /var/lib/apt/lists/*
RUN curl -LsSf https://astral.sh/uv/install.sh | env UV_INSTALL_DIR=/usr/local/bin sh

# Node.js 22 LTS for AntCanvas tests (Jammy's apt nodejs is v12, too old for ES2020 syntax).
RUN case "$(dpkg --print-architecture)" in \
      amd64) NODE_ARCH=x64; NODE_SHA=69b09dba5c8dcb05c4e4273a4340db1005abeafe3927efda2bc5b249e80437ec ;; \
      arm64) NODE_ARCH=arm64; NODE_SHA=08bfbf538bad0e8cbb0269f0173cca28d705874a67a22f60b57d99dc99e30050 ;; \
      *) echo "unsupported arch" >&2; exit 1 ;; \
    esac \
 && cd /tmp \
 && curl -fsSLO "https://nodejs.org/dist/v22.14.0/node-v22.14.0-linux-${NODE_ARCH}.tar.xz" \
 && echo "${NODE_SHA}  node-v22.14.0-linux-${NODE_ARCH}.tar.xz" | sha256sum -c - \
 && tar -xJf "node-v22.14.0-linux-${NODE_ARCH}.tar.xz" -C /usr/local --strip-components=1 \
 && rm -f "node-v22.14.0-linux-${NODE_ARCH}.tar.xz"

# Upstream curl 7.81.0, jammy's version, built only to link against. Debian builds
# libcurl with versioned symbols, so a binary linked against it asks for
# CURL_OPENSSL_4, and Fedora, openSUSE, and Arch, whose libcurl has no versions,
# print a loader warning on every run. Upstream curl has none, so the binary binds
# to any distribution's libcurl.so.4. Nothing from here ships.
RUN cd /tmp \
 && curl -fsSLO https://curl.se/download/curl-7.81.0.tar.xz \
 && echo "a067b688d1645183febc31309ec1f3cdce9213d02136b6a6de3d50f69c95a7d3  curl-7.81.0.tar.xz" | sha256sum -c - \
 && tar -xJf curl-7.81.0.tar.xz \
 && cd curl-7.81.0 \
 && CC=clang ./configure -q --prefix=/opt/curl-link --with-openssl --disable-static \
      --without-libpsl --disable-ldap --disable-manual >/dev/null \
 && make -s -j"$(nproc)" >/dev/null \
 && make -s install >/dev/null \
 && cd / && rm -rf /tmp/curl-7.81.0*
