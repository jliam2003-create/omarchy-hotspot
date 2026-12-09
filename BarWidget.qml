import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui

BarWidget {
  id: root
  moduleName: "io.github.jliam2003-create.hotspot"
  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  // Core hotspot state populated by scripts/hotspot-ctl.sh.
  property bool popupOpen: false
  property bool previewMode: false
  property bool hotspotActive: false
  property bool busy: false
  property string activeMode: ""
  property string selectedMode: "wifi-share"
  property string wifiIface: ""
  property string wifiSsid: ""
  property string wifiChannel: ""
  property string apIface: ""
  property string apSsid: ""
  property string apPassword: ""
  property string apIp: ""
  property string apChannel: ""
  property int clientsCount: 0
  property var connectedDevices: []
  property var blockedDevices: []
  property bool supportsConcurrent: false
  property bool hasDnsmasq: true
  property bool hasQrencode: true
  property bool hasRootHelper: true
  property string savedSsid: "Omarchy-Hotspot"
  property string savedPassword: ""
  property bool passwordVisible: false
  property bool copiedPassword: false
  property bool copiedInstall: false
  property bool copiedHelperInstall: false
  property string errorText: ""
  property var qrRows: []
  property int qrSize: 0

  readonly property string scriptPath: {
    var u = String(Qt.resolvedUrl("scripts/hotspot-ctl.sh"))
    return u.indexOf("file://") === 0 ? decodeURIComponent(u.slice(7)) : u
  }

  readonly property string helperInstallCommand: {
    var u = String(Qt.resolvedUrl("scripts/hotspot-root-helper.sh"))
    var p = u.indexOf("file://") === 0 ? decodeURIComponent(u.slice(7)) : u
    return "sudo install -D -o root -g root -m 0755 '" + p.replace(/'/g, "'\\''") + "' /usr/local/libexec/omarchy-hotspot-helper"
  }

  readonly property string effectivePassword: {
    return root.apPassword !== "" ? root.apPassword : root.savedPassword
  }

  readonly property string effectiveSsid: {
    return root.apSsid !== "" ? root.apSsid : root.savedSsid
  }

  // Neutralize markup before passing dynamic text to Omarchy-owned sinks
  // whose internal Text format the plugin cannot force to PlainText.
  function plainTextSafe(value) {
    return String(value || "").replace(/[<>]/g, "").trim()
  }

  onPopupOpenChanged: {
    if (!popupOpen) root.passwordVisible = false
  }

  function close() {
    root.popupOpen = false
  }

  function applyStatusJson(raw) {
    var trimmed = String(raw || "").trim()
    if (trimmed === "") return
    var data = null
    try {
      data = JSON.parse(trimmed)
    } catch (e) {
      return
    }
    if (!data || typeof data !== "object") return

    var wasActive = root.hotspotActive
    var prevSsid = root.apSsid
    var prevPass = root.apPassword

    root.hotspotActive = !!data.active
    root.activeMode = String(data.mode || "")
    root.wifiIface = String(data.wifiIface || "")
    root.wifiSsid = String(data.wifiSsid || "").trim()
    root.wifiChannel = String(data.wifiChannel || "")
    root.apIface = String(data.apIface || "")
    root.apSsid = String(data.apSsid || "")
    root.apPassword = String(data.apPassword || "")
    root.apIp = String(data.apIp || "")
    root.apChannel = String(data.apChannel || "")
    root.clientsCount = Math.max(0, Number(data.clients) || 0)
    root.connectedDevices = Array.isArray(data.connectedDevices) ? data.connectedDevices.slice(0, 32) : []
    root.blockedDevices = Array.isArray(data.blockedDevices) ? data.blockedDevices.slice(0, 32) : []
    root.supportsConcurrent = !!data.supportsConcurrent
    root.hasDnsmasq = !!data.hasDnsmasq
    root.hasQrencode = !!data.hasQrencode
    root.hasRootHelper = data.hasRootHelper !== undefined ? !!data.hasRootHelper : true

    if (data.savedSsid && !ssidField.activeFocus) {
      root.savedSsid = String(data.savedSsid)
      if (ssidField.text === "") ssidField.text = root.savedSsid
    }
    if (data.savedPassword && !passwordField.activeFocus) {
      root.savedPassword = String(data.savedPassword)
      if (passwordField.text === "") passwordField.text = root.savedPassword
    }
    if (data.savedMode && !root.hotspotActive) {
      var m = String(data.savedMode)
      if (m === "wifi-share" && root.supportsConcurrent) root.selectedMode = "wifi-share"
      else if (m === "direct") root.selectedMode = "direct"
      else root.selectedMode = root.supportsConcurrent ? "wifi-share" : "direct"
    }

    if (root.hotspotActive) {
      if (!wasActive || prevSsid !== root.apSsid || prevPass !== root.apPassword || root.qrSize === 0) {
        requestQr()
      }
    } else {
      root.qrRows = []
      root.qrSize = 0
    }
  }

  function refreshStatus() {
    if (statusProc.running) return
    statusProc.command = [root.scriptPath, "status"]
    statusProc.running = true
  }

  function requestQr() {
    if (!root.hasQrencode || !root.hotspotActive) {
      root.qrRows = []
      root.qrSize = 0
      return
    }
    var ssid = root.effectiveSsid
    var pass = root.effectivePassword
    if (ssid === "" || qrProc.running) return
    qrProc.payload = ssid + "\n" + pass + "\n"
    qrProc.stdinEnabled = true
    qrProc.command = [root.scriptPath, "qr"]
    qrProc.running = true
  }

  function parseQr(raw) {
    var lines = String(raw || "").trim().split(/\r?\n/).filter(function(l) { return l !== "" })
    if (lines.length === 0) {
      root.qrRows = []
      root.qrSize = 0
      return
    }
    var size = lines[0].length
    if (size !== lines.length) return
    for (var i = 0; i < lines.length; i++) {
      if (lines[i].length !== size || !/^[01]+$/.test(lines[i])) return
    }
    root.qrRows = lines
    root.qrSize = size
    qrCanvas.requestPaint()
  }

  function startHotspot() {
    if (root.busy || actionProc.running) return
    var ssid = (ssidField.text !== "" ? ssidField.text : root.savedSsid).trim()
    var pass = (passwordField.text !== "" ? passwordField.text : root.savedPassword)

    if (ssid.length < 1 || ssid.length > 32 || /[\r\n]/.test(ssid)) {
      root.errorText = strings.t("error.ssidRequired")
      return
    }
    if (pass.length < 8 || pass.length > 63 || /[\r\n]/.test(pass)) {
      root.errorText = strings.t("error.passwordLength")
      return
    }
    if (!root.hasDnsmasq) {
      root.errorText = strings.t("warn.noDnsmasq")
      return
    }
    if (root.selectedMode === "wifi-share" && !root.hasRootHelper) {
      root.errorText = strings.t("warn.noRootHelper")
      return
    }

    root.savedSsid = ssid
    root.savedPassword = pass
    root.errorText = ""
    root.busy = true
    actionProc.actionKind = "start"
    actionProc.payload = ssid + "\n" + pass + "\n"
    actionProc.stdinEnabled = true
    actionProc.command = [root.scriptPath, "start", root.selectedMode]
    actionProc.running = true
  }

  function stopHotspot() {
    if (root.busy || actionProc.running) return
    root.errorText = ""
    root.busy = true
    actionProc.actionKind = "stop"
    actionProc.payload = ""
    actionProc.stdinEnabled = false
    actionProc.command = [root.scriptPath, "stop"]
    actionProc.running = true
  }

  function toggleHotspot() {
    if (root.busy) return
    if (root.hotspotActive) stopHotspot()
    else startHotspot()
  }

  function disconnectDevice(mac) {
    var clean = String(mac || "").trim()
    if (!/^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$/.test(clean)) return
    if (deviceActionProc.running) return
    root.errorText = ""
    deviceActionProc.command = [root.scriptPath, "disconnect", clean]
    deviceActionProc.running = true
  }

  function unblockDevice(mac) {
    var clean = String(mac || "").trim()
    if (!/^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$/.test(clean)) return
    if (deviceActionProc.running) return
    root.errorText = ""
    deviceActionProc.command = [root.scriptPath, "unblock", clean]
    deviceActionProc.running = true
  }

  function copyToClipboard(value, whichFlag) {
    if (copyProc.running) copyProc.running = false
    copyProc.payload = String(value)
    copyProc.stdinEnabled = true
    copyProc.command = ["wl-copy"]
    copyProc.running = true
    if (whichFlag === "password") {
      root.copiedPassword = true
      copiedResetTimer.restart()
    } else if (whichFlag === "install") {
      root.copiedInstall = true
      copiedResetTimer.restart()
    } else if (whichFlag === "helperInstall") {
      root.copiedHelperInstall = true
      copiedResetTimer.restart()
    }
  }

  Component.onCompleted: {
    if (!root.previewMode) {
      refreshStatus()
      nmMonitorProc.running = true
    }
  }

  Translations {
    id: strings
    directory: Qt.resolvedUrl("i18n")
  }

  // Event-driven NetworkManager monitor: reacts to connection/device events
  // without polling while idle.
  Process {
    id: nmMonitorProc
    command: ["nmcli", "monitor"]
    stdout: SplitParser {
      onRead: function() {
        nmDebounceTimer.restart()
      }
    }
    onExited: {
      nmReconnectTimer.restart()
    }
  }

  Timer {
    id: nmDebounceTimer
    interval: 450
    repeat: false
    onTriggered: root.refreshStatus()
  }

  Timer {
    id: nmReconnectTimer
    interval: 5000
    repeat: false
    onTriggered: if (!nmMonitorProc.running) nmMonitorProc.running = true
  }

  // Only refresh connected station list while the popup is open and hotspot is active.
  Timer {
    id: clientRefreshTimer
    interval: 5000
    repeat: true
    running: root.popupOpen && root.hotspotActive
    onTriggered: root.refreshStatus()
  }

  Timer {
    id: copiedResetTimer
    interval: 1800
    repeat: false
    onTriggered: {
      root.copiedPassword = false
      root.copiedInstall = false
      root.copiedHelperInstall = false
    }
  }

  Process {
    id: statusProc
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.applyStatusJson(text)
    }
  }

  Process {
    id: actionProc
    property string actionKind: ""
    property string errBuf: ""
    property string payload: ""
    onStarted: {
      if (stdinEnabled) {
        write(payload)
        payload = ""
        stdinEnabled = false
      }
    }
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.applyStatusJson(text)
    }
    stderr: StdioCollector {
      waitForEnd: true
      onStreamFinished: actionProc.errBuf = String(text || "").trim()
    }
    onExited: function(exitCode) {
      actionProc.payload = ""
      root.busy = false
      if (exitCode !== 0) {
        root.errorText = actionProc.errBuf !== ""
          ? actionProc.errBuf
          : (actionProc.actionKind === "stop" ? strings.t("error.stopFailed") : strings.t("error.startFailed"))
      } else {
        root.errorText = ""
      }
      actionProc.errBuf = ""
      root.refreshStatus()
    }
  }

  Process {
    id: qrProc
    property string payload: ""
    onStarted: {
      if (stdinEnabled) {
        write(payload)
        payload = ""
        stdinEnabled = false
      }
    }
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.parseQr(text)
    }
    onExited: {
      qrProc.payload = ""
    }
  }

  Process {
    id: deviceActionProc
    property string errBuf: ""
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.applyStatusJson(text)
    }
    stderr: StdioCollector {
      waitForEnd: true
      onStreamFinished: deviceActionProc.errBuf = String(text || "").trim()
    }
    onExited: function(exitCode) {
      if (exitCode !== 0) {
        root.errorText = deviceActionProc.errBuf !== ""
          ? deviceActionProc.errBuf
          : strings.t("error.disconnectFailed")
      }
      deviceActionProc.errBuf = ""
      root.refreshStatus()
    }
  }

  Process {
    id: copyProc
    property string payload: ""
    onStarted: {
      if (stdinEnabled) {
        write(payload)
        payload = ""
        stdinEnabled = false
      }
    }
    onExited: {
      copyProc.payload = ""
    }
  }

  WidgetButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    active: root.hotspotActive
    text: {
      if (root.hotspotActive) {
        return root.clientsCount > 0
          ? "\u{F0002} " + Commons.I18n.formatNumber(root.clientsCount)
          : "\u{F0002}"
      }
      return "\u{F0BE1}"
    }
    tooltipText: root.hotspotActive
      ? strings.t("tooltip.on").arg(root.plainTextSafe(root.effectiveSsid))
      : strings.t("tooltip.off")
    onPressed: function(mouseButton) {
      if (mouseButton === Qt.RightButton) {
        root.toggleHotspot()
      } else {
        root.popupOpen = !root.popupOpen
        if (root.popupOpen) root.refreshStatus()
      }
    }
  }

  PopupCard {
    id: popup
    anchorItem: root
    bar: root.bar
    owner: root
    open: root.popupOpen
    contentWidth: popup.fittedContentWidth(Style.space(330))
    contentHeight: popup.fittedContentHeight(mainCol.implicitHeight)

    Column {
      id: mainCol
      width: parent.width
      spacing: Style.space(10)

      // Header: icon + title + status badge + toggle switch
      RowLayout {
        width: parent.width
        spacing: Style.space(8)

        Text {
          textFormat: Text.PlainText
          text: root.hotspotActive ? "\u{F0002}" : "\u{F0BE1}"
          color: root.hotspotActive ? Commons.Color.accent : Commons.Color.popups.text
          font.family: Style.font.family
          font.pixelSize: Style.font.title
        }

        Column {
          Layout.fillWidth: true
          spacing: Style.space(2)

          Text {
            textFormat: Text.PlainText
            text: strings.t("title")
            color: Commons.Color.popups.text
            font.family: Style.font.family
            font.pixelSize: Style.font.subtitle
            font.bold: true
            elide: Text.ElideRight
            width: parent.width
          }

          Text {
            textFormat: Text.PlainText
            text: root.busy
              ? strings.t("status.busy")
              : (root.hotspotActive
                  ? strings.t("status.active") + " · " + strings.tn("info.devices", root.clientsCount).arg(Commons.I18n.formatNumber(root.clientsCount))
                  : strings.t("status.off"))
            color: root.hotspotActive ? Commons.Color.accent : Qt.alpha(Commons.Color.popups.text, 0.7)
            font.family: Style.font.family
            font.pixelSize: Style.font.bodySmall
            elide: Text.ElideRight
            width: parent.width
          }
        }

        ToggleSwitch {
          checked: root.hotspotActive
          busy: root.busy
          foreground: Commons.Color.popups.text
          accent: Commons.Color.accent
          onToggled: root.toggleHotspot()
        }
      }

      // Missing dnsmasq warning banner
      BorderSurface {
        visible: !root.hasDnsmasq
        width: parent.width
        implicitHeight: warnCol.implicitHeight + Style.space(16)
        radius: Style.cornerRadius
        color: Qt.alpha(Commons.Color.accent, 0.12)
        borderSpec: Border.controlSpec("normal", Commons.Color.accent, Commons.Color.accent)

        Column {
          id: warnCol
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.top: parent.top
          anchors.margins: Style.space(8)
          spacing: Style.space(6)

          Text {
            width: parent.width
            textFormat: Text.PlainText
            wrapMode: Text.WordWrap
            text: strings.t("warn.noDnsmasq")
            color: Commons.Color.popups.text
            font.family: Style.font.family
            font.pixelSize: Style.font.bodySmall
          }

          Button {
            text: root.copiedInstall ? strings.t("action.copied") : strings.t("action.copyInstall")
            iconText: "\u{F018F}"
            bordered: true
            foreground: Commons.Color.popups.text
            accent: Commons.Color.accent
            onClicked: root.copyToClipboard("omarchy-pkg-add dnsmasq", "install")
          }
        }
      }

      // Missing/outdated root helper banner (Share Wi-Fi AP+STA mode)
      BorderSurface {
        visible: root.hasDnsmasq && !root.hotspotActive && root.selectedMode === "wifi-share" && !root.hasRootHelper
        width: parent.width
        implicitHeight: helperWarnCol.implicitHeight + Style.space(16)
        radius: Style.cornerRadius
        color: Qt.alpha(Commons.Color.accent, 0.12)
        borderSpec: Border.controlSpec("normal", Commons.Color.accent, Commons.Color.accent)

        Column {
          id: helperWarnCol
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.top: parent.top
          anchors.margins: Style.space(8)
          spacing: Style.space(6)

          Text {
            width: parent.width
            textFormat: Text.PlainText
            wrapMode: Text.WordWrap
            text: strings.t("warn.noRootHelper")
            color: Commons.Color.popups.text
            font.family: Style.font.family
            font.pixelSize: Style.font.bodySmall
          }

          Button {
            text: root.copiedHelperInstall ? strings.t("action.copied") : strings.t("action.copyInstall")
            iconText: "\u{F018F}"
            bordered: true
            foreground: Commons.Color.popups.text
            accent: Commons.Color.accent
            onClicked: root.copyToClipboard(root.helperInstallCommand, "helperInstall")
          }
        }
      }

      // Error banner
      BorderSurface {
        visible: root.errorText !== ""
        width: parent.width
        implicitHeight: errLbl.implicitHeight + Style.space(14)
        radius: Style.cornerRadius
        color: Qt.rgba(0.85, 0.22, 0.22, 0.18)
        borderSpec: Border.controlSpec("normal", "#ff6b6b", "#ff6b6b")

        Text {
          id: errLbl
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          anchors.margins: Style.space(7)
          textFormat: Text.PlainText
          wrapMode: Text.WordWrap
          text: root.errorText
          color: Commons.Color.popups.text
          font.family: Style.font.family
          font.pixelSize: Style.font.bodySmall
        }
      }

      // ==================== ACTIVE HOTSPOT VIEW ====================
      Column {
        visible: root.hotspotActive
        width: parent.width
        spacing: Style.space(10)

        // Credentials box: SSID + Hotspot Password (visible/toggleable + copy) + IP/channel
        BorderSurface {
          width: parent.width
          implicitHeight: credCol.implicitHeight + Style.space(16)
          radius: Style.cornerRadius
          color: Qt.alpha(Commons.Color.popups.text, 0.05)
          borderSpec: Border.controlSpec("normal", Commons.Color.popups.text, Commons.Color.accent)

          Column {
            id: credCol
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: parent.top
            anchors.margins: Style.space(8)
            spacing: Style.space(6)

            // Active SSID + meta
            RowLayout {
              width: parent.width
              spacing: Style.space(6)

              Text {
                Layout.fillWidth: true
                textFormat: Text.PlainText
                text: root.effectiveSsid
                color: Commons.Color.popups.text
                font.family: Style.font.family
                font.pixelSize: Style.font.body
                font.bold: true
                elide: Text.ElideRight
              }

              Text {
                visible: root.apChannel !== ""
                textFormat: Text.PlainText
                text: strings.t("info.channel").arg(root.apChannel)
                color: Qt.alpha(Commons.Color.popups.text, 0.7)
                font.family: Style.font.family
                font.pixelSize: Style.font.bodySmall
              }

              Text {
                visible: root.apIp !== ""
                textFormat: Text.PlainText
                text: root.apIp
                color: Qt.alpha(Commons.Color.popups.text, 0.7)
                font.family: Style.font.family
                font.pixelSize: Style.font.bodySmall
              }
            }

            // Hotspot Password row
            RowLayout {
              width: parent.width
              spacing: Style.space(6)

              Column {
                Layout.fillWidth: true
                spacing: Style.space(1)

                Text {
                  textFormat: Text.PlainText
                  text: strings.t("info.password")
                  color: Qt.alpha(Commons.Color.popups.text, 0.65)
                  font.family: Style.font.family
                  font.pixelSize: Style.font.bodySmall
                }

                Text {
                  width: parent.width
                  textFormat: Text.PlainText
                  text: root.passwordVisible
                    ? root.effectivePassword
                    : "\u25CF\u25CF\u25CF\u25CF\u25CF\u25CF\u25CF\u25CF"
                  color: Commons.Color.accent
                  font.family: Style.font.family
                  font.pixelSize: Style.font.body
                  font.bold: true
                  elide: Text.ElideRight
                }
              }

              Button {
                iconText: root.passwordVisible ? "\u{F06D1}" : "\u{F06D0}"
                bordered: true
                foreground: Commons.Color.popups.text
                accent: Commons.Color.accent
                onClicked: root.passwordVisible = !root.passwordVisible
              }

              Button {
                text: root.copiedPassword ? strings.t("action.copied") : ""
                iconText: "\u{F018F}"
                bordered: true
                foreground: Commons.Color.popups.text
                accent: Commons.Color.accent
                onClicked: root.copyToClipboard(root.effectivePassword, "password")
              }
            }
          }
        }

        // Wi-Fi QR code (when qrencode generated a valid matrix)
        Column {
          visible: root.qrSize > 0
          width: parent.width
          spacing: Style.space(4)

          Rectangle {
            anchors.horizontalCenter: parent.horizontalCenter
            width: Style.space(136)
            height: Style.space(136)
            radius: Math.min(Style.space(6), Style.cornerRadius)
            color: "#ffffff"

            Canvas {
              id: qrCanvas
              anchors.fill: parent
              anchors.margins: Style.space(8)
              onPaint: {
                var ctx = getContext("2d")
                ctx.fillStyle = "#ffffff"
                ctx.fillRect(0, 0, width, height)
                if (root.qrSize <= 0 || root.qrRows.length !== root.qrSize) return
                var cell = width / root.qrSize
                ctx.fillStyle = "#000000"
                for (var r = 0; r < root.qrSize; r++) {
                  var row = root.qrRows[r]
                  for (var c = 0; c < root.qrSize; c++) {
                    if (row.charAt(c) === "1") {
                      ctx.fillRect(Math.floor(c * cell), Math.floor(r * cell), Math.ceil(cell), Math.ceil(cell))
                    }
                  }
                }
              }
            }
          }

          Text {
            anchors.horizontalCenter: parent.horizontalCenter
            textFormat: Text.PlainText
            text: strings.t("info.scanHint")
            color: Qt.alpha(Commons.Color.popups.text, 0.65)
            font.family: Style.font.family
            font.pixelSize: Style.font.bodySmall
          }
        }

        // Connected Users section
        BorderSurface {
          width: parent.width
          implicitHeight: usersCol.implicitHeight + Style.space(16)
          radius: Style.cornerRadius
          color: Qt.alpha(Commons.Color.popups.text, 0.04)
          borderSpec: Border.controlSpec("normal", Commons.Color.popups.text, Commons.Color.accent)

          Column {
            id: usersCol
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: parent.top
            anchors.margins: Style.space(8)
            spacing: Style.space(6)

            RowLayout {
              width: parent.width
              spacing: Style.space(6)

              Text {
                textFormat: Text.PlainText
                text: "\u{F0FB0}"
                color: Commons.Color.accent
                font.family: Style.font.family
                font.pixelSize: Style.font.body
              }

              Text {
                Layout.fillWidth: true
                textFormat: Text.PlainText
                text: strings.t("info.connectedUsers")
                color: Commons.Color.popups.text
                font.family: Style.font.family
                font.pixelSize: Style.font.bodySmall
                font.bold: true
              }

              Text {
                textFormat: Text.PlainText
                text: Commons.I18n.formatNumber(root.clientsCount)
                color: Commons.Color.accent
                font.family: Style.font.family
                font.pixelSize: Style.font.bodySmall
                font.bold: true
              }
            }

            Text {
              visible: root.connectedDevices.length === 0
              width: parent.width
              textFormat: Text.PlainText
              text: strings.t("info.noUsers")
              color: Qt.alpha(Commons.Color.popups.text, 0.6)
              font.family: Style.font.family
              font.pixelSize: Style.font.bodySmall
            }

            Repeater {
              model: root.connectedDevices

              delegate: RowLayout {
                required property var modelData
                width: usersCol.width
                spacing: Style.space(6)

                Column {
                  Layout.fillWidth: true
                  spacing: Style.space(1)

                  Text {
                    width: parent.width
                    textFormat: Text.PlainText
                    text: {
                      var n = String(modelData.name || "").trim()
                      if (n !== "") return n
                      var ip = String(modelData.ip || "").trim()
                      return ip !== "" ? ip : strings.t("info.unknownDevice")
                    }
                    color: Commons.Color.popups.text
                    font.family: Style.font.family
                    font.pixelSize: Style.font.bodySmall
                    font.bold: true
                    elide: Text.ElideRight
                  }

                  Text {
                    width: parent.width
                    textFormat: Text.PlainText
                    text: {
                      var parts = []
                      if (modelData.name && modelData.ip) parts.push(String(modelData.ip))
                      if (modelData.mac) parts.push(String(modelData.mac))
                      return parts.join(" · ")
                    }
                    color: Qt.alpha(Commons.Color.popups.text, 0.6)
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    elide: Text.ElideRight
                  }
                }

                Text {
                  visible: !!modelData.signal
                  textFormat: Text.PlainText
                  text: String(modelData.signal || "")
                  color: Qt.alpha(Commons.Color.popups.text, 0.7)
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                }

                Button {
                  visible: !!modelData.mac
                  iconText: "\u{F0156}"
                  tooltipText: strings.t("action.disconnect")
                  bordered: true
                  horizontalPadding: Style.space(5)
                  verticalPadding: Style.space(3)
                  foreground: Commons.Color.popups.text
                  accent: Commons.Color.accent
                  onClicked: root.disconnectDevice(modelData.mac)
                }
              }
            }

            // Disconnected (blocked for this session) devices with Allow button
            Column {
              visible: root.blockedDevices.length > 0
              width: usersCol.width
              spacing: Style.space(4)
              topPadding: Style.space(4)

              Text {
                textFormat: Text.PlainText
                text: strings.t("info.blockedUsers")
                color: Qt.alpha(Commons.Color.popups.text, 0.6)
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
                font.bold: true
              }

              Repeater {
                model: root.blockedDevices

                delegate: RowLayout {
                  required property var modelData
                  width: usersCol.width
                  spacing: Style.space(6)

                  Text {
                    Layout.fillWidth: true
                    textFormat: Text.PlainText
                    text: {
                      var n = String(modelData.name || "").trim()
                      return n !== "" ? n + " (" + String(modelData.mac || "") + ")" : String(modelData.mac || "")
                    }
                    color: Qt.alpha(Commons.Color.popups.text, 0.65)
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    elide: Text.ElideRight
                  }

                  Button {
                    text: strings.t("action.unblock")
                    iconText: "\u{F099B}"
                    bordered: true
                    horizontalPadding: Style.space(6)
                    verticalPadding: Style.space(2)
                    fontSize: Style.font.caption
                    foreground: Commons.Color.popups.text
                    accent: Commons.Color.accent
                    onClicked: root.unblockDevice(modelData.mac)
                  }
                }
              }
            }
          }
        }

        // Stop Hotspot button
        Button {
          width: parent.width
          text: root.busy ? strings.t("status.busy") : strings.t("action.stop")
          iconText: "\u{F0BE1}"
          bordered: true
          selected: true
          foreground: Commons.Color.popups.text
          accent: Commons.Color.accent
          onClicked: root.stopHotspot()
        }
      }

      // ==================== SETUP / OFF VIEW ====================
      Column {
        visible: !root.hotspotActive
        width: parent.width
        spacing: Style.space(8)

        // Mode switcher: Share Wi-Fi (AP+STA) vs Direct AP
        Column {
          width: parent.width
          spacing: Style.space(4)

          Text {
            textFormat: Text.PlainText
            text: strings.t("mode.label")
            color: Qt.alpha(Commons.Color.popups.text, 0.75)
            font.family: Style.font.family
            font.pixelSize: Style.font.bodySmall
          }

          RowLayout {
            width: parent.width
            spacing: Style.space(6)

            Button {
              Layout.fillWidth: true
              text: strings.t("mode.wifiShare")
              bordered: true
              selected: root.selectedMode === "wifi-share"
              foreground: Commons.Color.popups.text
              accent: Commons.Color.accent
              onClicked: if (root.supportsConcurrent) root.selectedMode = "wifi-share"
            }

            Button {
              Layout.fillWidth: true
              text: strings.t("mode.direct")
              bordered: true
              selected: root.selectedMode === "direct"
              foreground: Commons.Color.popups.text
              accent: Commons.Color.accent
              onClicked: root.selectedMode = "direct"
            }
          }

          Text {
            width: parent.width
            textFormat: Text.PlainText
            wrapMode: Text.WordWrap
            text: {
              if (root.wifiIface === "") return strings.t("warn.noWifi")
              if (root.selectedMode === "wifi-share") {
                if (!root.supportsConcurrent) return strings.t("mode.hintNoConcurrent")
                if (root.wifiSsid !== "" && root.wifiChannel !== "") {
                  return strings.t("mode.hintConcurrent").arg(root.wifiSsid).arg(root.wifiChannel)
                }
                return strings.t("mode.hintConcurrentIdle")
              }
              return strings.t("mode.hintDirect")
            }
            color: Qt.alpha(Commons.Color.popups.text, 0.65)
            font.family: Style.font.family
            font.pixelSize: Style.font.caption
          }
        }

        // SSID input
        Column {
          width: parent.width
          spacing: Style.space(4)

          Text {
            textFormat: Text.PlainText
            text: strings.t("field.ssid")
            color: Qt.alpha(Commons.Color.popups.text, 0.75)
            font.family: Style.font.family
            font.pixelSize: Style.font.bodySmall
          }

          TextField {
            id: ssidField
            width: parent.width
            text: root.savedSsid
            placeholderText: strings.t("field.ssidPlaceholder")
            maximumLength: 32
            foreground: Commons.Color.popups.text
            accent: Commons.Color.accent
            onAccepted: root.startHotspot()
          }
        }

        // Hotspot Password input (with show/hide toggle + copy button)
        Column {
          width: parent.width
          spacing: Style.space(4)

          Text {
            textFormat: Text.PlainText
            text: strings.t("field.password")
            color: Qt.alpha(Commons.Color.popups.text, 0.75)
            font.family: Style.font.family
            font.pixelSize: Style.font.bodySmall
          }

          RowLayout {
            width: parent.width
            spacing: Style.space(6)

            TextField {
              id: passwordField
              Layout.fillWidth: true
              text: root.savedPassword
              placeholderText: strings.t("field.passwordPlaceholder")
              password: true
              revealed: root.passwordVisible
              maximumLength: 63
              foreground: Commons.Color.popups.text
              accent: Commons.Color.accent
              onAccepted: root.startHotspot()
            }

            Button {
              iconText: root.passwordVisible ? "\u{F06D1}" : "\u{F06D0}"
              bordered: true
              foreground: Commons.Color.popups.text
              accent: Commons.Color.accent
              onClicked: root.passwordVisible = !root.passwordVisible
            }

            Button {
              iconText: "\u{F018F}"
              bordered: true
              foreground: Commons.Color.popups.text
              accent: Commons.Color.accent
              onClicked: root.copyToClipboard(passwordField.text !== "" ? passwordField.text : root.savedPassword, "password")
            }
          }
        }

        // Start Hotspot button
        Button {
          width: parent.width
          text: root.busy ? strings.t("status.busy") : strings.t("action.start")
          iconText: "\u{F0002}"
          bordered: true
          selected: true
          foreground: Commons.Color.popups.text
          accent: Commons.Color.accent
          onClicked: root.startHotspot()
        }
      }
    }
  }
}
