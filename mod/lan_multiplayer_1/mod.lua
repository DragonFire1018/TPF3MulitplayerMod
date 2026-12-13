function data()
  return {
    info = {
      minorVersion = 1,
      severityAdd = "NONE",
      severityRemove = "WARNING",
      name = _("LAN Multiplayer"),
      description = _("Gemeinsam auf einer Karte spielen: zwei (oder mehr) PCs im selben Netzwerk. " ..
        "Jeder Spieler führt seine eigene Transportfirma (Fahrzeuge, Linien, Kasse), " ..
        "Gleise, Straßen und Bahnhöfe werden gemeinsam genutzt. Benötigt die LAN-MP-Bridge " ..
        "(liegt dem Mod bei) auf jedem PC."),
      tags = { "Script Mod", "Multiplayer" },
      authors = {
        { name = "TPF3MulitplayerMod", role = "CREATOR" },
      },
    },
    runFn = function(settings)
    end,
  }
end
