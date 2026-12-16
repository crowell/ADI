# escape=`
FROM mcr.microsoft.com/windows/server:ltsc2022
WORKDIR C:\ADI
COPY . .
ENV ADI_R2=C:\ADI\r2\bin\radare2.exe `
    R2_LIBR_PLUGINS=C:\ADI\plugins `
    SLEIGHHOME=C:\ADI\plugins\r2ghidra_sleigh `
    QT_QPA_PLATFORM=offscreen `
    QT_QPA_FONTDIR=C:\Windows\Fonts `
    QTSWIFTUI_SCREENSHOT=C:\captures\desktop.png `
    QTSWIFTUI_CAPTURE_DELAY_MS=6000
ENTRYPOINT ["C:\\ADI\\ADI.exe", "--sample"]
