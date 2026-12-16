FROM swift:6.2-noble AS toolchain
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    qt6-base-dev pkg-config fonts-dejavu-core libssl-dev libx11-dev curl unzip xvfb xauth xdotool \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /src
ENV QT_QPA_PLATFORM=offscreen

FROM toolchain AS dependencies
COPY Package.swift ./
COPY Docker/Package.resolved ./
RUN swift package resolve --force-resolved-versions

FROM toolchain AS r2

# Matching upstream builds. Verify both assets before extraction, including
# when the BuildKit cache is shared between ARM64 and x86-64 builds.
RUN --mount=type=cache,id=adi-r2,target=/var/cache/adi-r2,sharing=locked <<'SH'
set -eu
cd /var/cache/adi-r2
version=6.2.6
arch="$(dpkg --print-architecture)"
case "$arch" in
    arm64)
        cpu=arm
        r2_sha=527a8c8a970d5d5013d46ba20d50ef884e33650285c9b3ced64f225b87b7573d
        ghidra_sha=91053ea6d56900ee422d0854907d430fa689fed8059d880073ba9569d04d747d
        ;;
    amd64)
        cpu=x86
        r2_sha=0dddf90e217e38a6a658881b9ec7e217198487c75b7f82a332b3cbd30834636f
        ghidra_sha=eba7384221594308a434eedda958e16f07c95fdf3938474e16b3978c0d3d053b
        ;;
    *) echo "Unsupported architecture: $arch" >&2; exit 1 ;;
esac
fetch() {
    if ! echo "$3  $2" | sha256sum -c --status -; then
        curl -fsSL --retry 4 -o "$2" "https://github.com/radareorg/$1/releases/download/$version/$2"
    fi
    echo "$3  $2" | sha256sum -c -
}
deb="radare2_${version}_${arch}.deb"
zip="r2ghidra-$version-linux-$cpu-64.zip"
fetch radare2 "$deb" "$r2_sha"
fetch r2ghidra "$zip" "$ghidra_sha"
dpkg-deb -x "$deb" /tmp/adi-r2
mv /tmp/adi-r2/usr /opt/adi-r2
unzip -q "$zip" 'plugins/*' -d /opt/adi-r2

# Scope the backend's library search to r2. The GUI can run under any UID
# without r2pm, a login shell or a pre-populated home directory.
cat >/opt/adi-r2/bin/adi-r2 <<'SCRIPT'
#!/bin/sh
export R2_PREFIX=/opt/adi-r2
export LD_LIBRARY_PATH="$R2_PREFIX/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export R2_LIBR_PLUGINS="$R2_PREFIX/plugins"
export SLEIGHHOME="$R2_LIBR_PLUGINS/r2ghidra_sleigh"
exec "$R2_PREFIX/bin/radare2" "$@"
SCRIPT
chmod 755 /opt/adi-r2/bin/adi-r2
ln -sf adi-r2 /opt/adi-r2/bin/r2
/opt/adi-r2/bin/r2 -NqS -e scr.color=0 -c 's entry0;af;pdgj' /bin/true | grep -q '"code":'
SH

FROM dependencies AS source
COPY Sources Sources
COPY Tests Tests
COPY Examples Examples
RUN mkdir -p /opt/adi/bin && clang -g -O0 -ffile-prefix-map=/src=. Examples/WordCount.c -o /opt/adi/bin/WordCount

FROM source AS test
RUN apt-get update && apt-get install -y --no-install-recommends xclip && rm -rf /var/lib/apt/lists/*
RUN swift build -j 4 --build-tests
COPY --from=r2 /opt/adi-r2 /opt/adi-r2
COPY Docker/test-ui.sh Docker/test-ui.sh
ENV ADI_R2=/opt/adi-r2/bin/r2 ADI_SAMPLE=/opt/adi/bin/WordCount
CMD ["sh", "-c", "swift test --skip-build && sh Docker/test-ui.sh"]

FROM source AS build
RUN swift build -j 4 -c release --product ADI && cp .build/release/ADI /opt/adi/bin/ADI

FROM toolchain AS runtime
RUN useradd --create-home --uid 10001 adi
COPY --from=r2 /opt/adi-r2 /opt/adi-r2
ENV ADI_R2=/opt/adi-r2/bin/r2 ADI_SAMPLE=/opt/adi/bin/WordCount QT_QPA_PLATFORM=xcb
USER adi
WORKDIR /home/adi

FROM runtime AS desktop
COPY --from=build /opt/adi /opt/adi
ENTRYPOINT ["/opt/adi/bin/ADI"]
CMD ["--sample"]

# Browser access via a host loopback port. Only the proxy listens outside the container.
FROM runtime AS browser
USER root
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    novnc websockify x11vnc openbox tini && rm -rf /var/lib/apt/lists/*
COPY --chmod=755 Docker/desktop.sh /opt/adi/bin/desktop
COPY --from=build /opt/adi /opt/adi
USER adi
EXPOSE 6080
ENTRYPOINT ["/usr/bin/tini", "-g", "--", "xvfb-run", "-a", "-s", "-screen 0 1440x900x24 -nolisten tcp", "/opt/adi/bin/desktop"]
CMD ["--sample"]
