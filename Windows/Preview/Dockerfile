# Swift Foundation needs SaferiIsExecutableFileType, missing in trixie's Wine 10.
FROM debian:trixie-slim AS wine
ADD --checksum=sha256:b444da7a05bb22f8e9855d34c2c2e98972cf2b3a234ef4fbb7185bf4dd6ec1a8 \
    https://dl.winehq.org/wine-builds/debian/pool/main/w/wine/wine-devel-amd64_12.0~rc2~trixie-1_amd64.deb /tmp/x64.deb
ADD --checksum=sha256:6dd557ab3310c27d2890c8941cc00890d23e2b2280f16ee40e048fada98406b4 \
    https://dl.winehq.org/wine-builds/debian/pool/main/w/wine/wine-devel_12.0~rc2~trixie-1_amd64.deb /tmp/common.deb
RUN dpkg-deb -x /tmp/x64.deb / && dpkg-deb -x /tmp/common.deb /

FROM debian:trixie-slim
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    novnc websockify x11vnc xvfb xauth openbox tini fonts-liberation fonts-dejavu-core \
    libgl1 libegl1 libxcomposite1 libxcursor1 libxi6 libxrandr2 libxxf86vm1 libxkbcommon0 \
    && rm -rf /var/lib/apt/lists/* && useradd -m -u 10001 adi
COPY --from=wine /opt/wine-devel /opt/wine-devel
COPY --chmod=755 preview.sh /usr/local/bin/preview
USER adi
WORKDIR /home/adi
ENV PATH="/opt/wine-devel/bin:${PATH}" WINEPREFIX=/home/adi/.wine WINEARCH=win64 \
    WINEDEBUG=-all WINEDLLOVERRIDES="mscoree,mshtml=" QT_QPA_PLATFORM=windows QT_OPENGL=software
EXPOSE 6080
ENTRYPOINT ["/usr/bin/tini", "-g", "--", "xvfb-run", "-a", "-s", "-screen 0 1500x944x24 -nolisten tcp -noreset", "preview"]
