require("hyper_meh")
require("coffee")
require("clipboard_actions")
-- N.B. clipboard_sequences sets up own bindings
-- require("clipboard_sequences")
require("misc")
notifications = require("notifications")

hs.hotkey.bind(hyper, "N", notifications.activate)

bindApps(
    {
        a = "Anytype",
        c = "Claude",
        e = "/Users/rprakapchuk/Applications/Home Manager Apps/Emacs.app",
        i = "IntelliJ IDEA",
        l = "Slack",
        s = "Google Chrome",
        t = "Ghostty",
        z = "zoom.us"
    }
)

bindActions(
    {
        g = goURL,
        j = goJ,
        k = toggleCoffee
    }
)

-- normalizeDeleteWord()

killZoomOnMonitorOff():start()
hideChromeUSBPopup()

require("keystats")

hs.alert.show("Hammerspoon is ready")
