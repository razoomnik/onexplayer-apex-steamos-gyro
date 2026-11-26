import QtQuick
import org.kde.kirigami as Kirigami
import org.kde.plasma.components as PlasmaComponents
import org.kde.plasma.core as PlasmaCore
import org.kde.plasma.plasmoid
import org.kde.plasma.plasma5support as Plasma5Support

PlasmoidItem {
    id: root

    // The package is installed in ~/.local/share, which survives SteamOS updates.
    readonly property string helper: "/home/deck/.local/share/plasma/plasmoids/" +
        "local.onexfly.charge-toggle/contents/scripts/charge-control"
    // Below this the battery is idle; a working block reads 0 W.
    readonly property real idleWatts: 1.0
    property string mode: ""
    property string limit: "?"
    property string charge: "?"
    property string batteryStatus: ""
    property real batteryWatts: 0
    property bool acOnline: false
    property int chargingSamples: 0
    property double lastModeRefresh: 0
    property string statusError: ""
    property string batteryError: ""
    property string actionError: ""
    property bool busy: false

    readonly property bool blocked: mode === "inhibit-charge" || mode === "inhibit-charge-awake"
    // The EC can keep reporting "Charging" at 0 W while blocked, so measured power decides.
    readonly property bool charging: batteryStatus === "Charging" && batteryWatts >= idleWatts
    readonly property bool discharging: batteryStatus === "Discharging" && batteryWatts >= idleWatts
    // Several samples in a row, so the lag right after switching is not reported.
    readonly property bool chargingDespiteBlock: blocked && chargingSamples >= 3
    readonly property bool drainingOnAc: blocked && acOnline && discharging
    readonly property bool chargingDespiteLimit: mode === "auto" &&
        Number(charge) > Number(limit) && charging
    readonly property string flowText: charging ? "заряжается, " + batteryWatts.toFixed(1) + " Вт" :
        discharging ? "разряжается, " + batteryWatts.toFixed(1) + " Вт" :
        "не заряжается и не разряжается"
    readonly property string errorText: actionError || statusError || batteryError
    // A lock is easy to distinguish from Plasma's own battery indicator.
    readonly property string iconName: errorText || !mode || chargingDespiteBlock ? "dialog-warning" :
        blocked ? "object-locked" : "object-unlocked"

    Plasmoid.icon: iconName
    Plasmoid.status: errorText || !mode || chargingDespiteBlock ?
        PlasmaCore.Types.NeedsAttentionStatus : PlasmaCore.Types.ActiveStatus
    toolTipMainText: chargingDespiteBlock ? "Запрет задан, но батарея заряжается" :
        chargingDespiteLimit ? "Зарядка идёт выше заданного лимита" :
        blocked ? "Запрет зарядки задан" : mode === "auto" ?
        "Автоматический режим зарядки" : "Состояние зарядки неизвестно"
    toolTipSubText: errorText || ("Аккумулятор: " + charge + "% · " + flowText +
        "\nЛимит EC: " + limit + "% · режим: " + mode +
        (drainingOnAc ? "\nБлоку питания не хватает мощности, батарея подразряжается" : "") +
        "\nНажмите, чтобы переключить")
    activationTogglesExpanded: false
    preferredRepresentation: compactRepresentation

    function refreshBattery() {
        commands.connectSource(helper + " battery")
    }

    // Reading the EC goes through pkexec, which logs every call, so it is polled
    // rarely and re-read when the battery suggests the mode has changed.
    function refreshMode(force) {
        if (busy || (!force && Date.now() - lastModeRefresh < 30000)) {
            return
        }
        lastModeRefresh = Date.now()
        commands.connectSource(helper + " status")
    }

    function toggle() {
        if (busy) {
            return
        }
        busy = true
        actionError = ""
        chargingSamples = 0
        commands.connectSource(helper + (blocked ? " allow" : " block"))
    }

    Plasma5Support.DataSource {
        id: commands
        engine: "executable"
        connectedSources: []

        onNewData: (sourceName, data) => {
            disconnectSource(sourceName)
            const exitCode = Number(data["exit code"])
            const output = String(data["stdout"] || "").trim()
            const error = String(data["stderr"] || "").trim()
            if (sourceName.endsWith(" battery")) {
                const parts = output.split("|")
                if (exitCode !== 0 || parts.length !== 4) {
                    root.batteryError = error || "Не удалось прочитать состояние батареи"
                    root.chargingSamples = 0
                    return
                }
                root.charge = parts[0]
                root.batteryStatus = parts[1]
                root.batteryWatts = Number(parts[2]) / 1000000 || 0
                root.acOnline = parts[3] === "1"
                root.batteryError = ""
                root.chargingSamples = root.blocked && root.charging ? root.chargingSamples + 1 : 0
                if (root.chargingSamples === 1) {
                    // Charging while shown as blocked: the EC may have dropped the block.
                    root.refreshMode()
                }
            } else if (sourceName.endsWith(" status")) {
                if (exitCode !== 0) {
                    root.mode = ""
                    root.limit = "?"
                    root.statusError = error || "Не удалось прочитать состояние зарядки"
                    return
                }
                const parts = output.split("|")
                if (parts.length !== 4) {
                    root.mode = ""
                    root.statusError = "Неожиданный ответ контроллера"
                    return
                }
                root.mode = parts[0]
                root.limit = parts[2]
                root.statusError = ""
            } else {
                root.busy = false
                if (exitCode !== 0) {
                    root.actionError = error || "Не удалось переключить зарядку"
                    actionErrorTimer.restart()
                }
                root.refreshMode(true)
                root.refreshBattery()
            }
        }
    }

    Timer {
        interval: 5000
        running: true
        repeat: true
        triggeredOnStart: true
        onTriggered: root.refreshBattery()
    }

    Timer {
        interval: 120000
        running: true
        repeat: true
        triggeredOnStart: true
        onTriggered: root.refreshMode()
    }

    Timer {
        id: actionErrorTimer
        interval: 30000
        onTriggered: root.actionError = ""
    }

    compactRepresentation: MouseArea {
        implicitWidth: Kirigami.Units.iconSizes.medium
        implicitHeight: Kirigami.Units.iconSizes.medium
        hoverEnabled: true
        enabled: !root.busy
        onClicked: root.toggle()

        Kirigami.Icon {
            anchors.fill: parent
            source: root.iconName
            opacity: root.busy ? 0.5 : 1
        }
    }

    fullRepresentation: PlasmaComponents.Label {
        text: root.toolTipMainText + "\n" + root.toolTipSubText
        padding: Kirigami.Units.largeSpacing
    }
}
