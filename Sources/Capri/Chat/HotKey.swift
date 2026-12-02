import Carbon.HIToolbox

/// Raccourcis clavier globaux (actifs même quand une autre app est au premier plan).
///
/// On utilise la vieille API Carbon `RegisterEventHotKey` : elle est toujours là, et surtout
/// elle ne demande AUCUNE permission (contrairement à la surveillance de tout le clavier).
/// Elle sait aussi dire quand la touche est RELÂCHÉE : parfait pour « maintenir pour parler ».
///
/// Raccourcis de Capri :
/// - ⌃⌥C : ouvrir / fermer la discussion (⌃⌥Espace sert déjà à changer de clavier sur macOS) ;
/// - ⌃⌥V (maintenu) : lui parler, le message part au relâchement.
@MainActor
final class HotKey {
    static let chatDisplayName = "⌃⌥C"
    static let talkDisplayName = "⌃⌥V (maintenir)"

    private static var nextID: UInt32 = 1
    private static var all: [UInt32: HotKey] = [:]
    private static var handlerInstalled = false

    private let id: UInt32
    private var hotKeyRef: EventHotKeyRef?
    private let onPress: () -> Void
    private let onRelease: () -> Void

    /// `keyCode` : une constante kVK_… ; `modifiers` : controlKey | optionKey…
    init(keyCode: Int, modifiers: Int, name: String, onPress: @escaping () -> Void, onRelease: @escaping () -> Void = {}) {
        id = Self.nextID
        Self.nextID += 1
        self.onPress = onPress
        self.onRelease = onRelease
        Self.installHandler()
        Self.all[id] = self
        let hotKeyID = EventHotKeyID(signature: OSType(0x43505249), id: id)   // 'CPRI'
        let status = RegisterEventHotKey(UInt32(keyCode), UInt32(modifiers), hotKeyID,
                                         GetApplicationEventTarget(), 0, &hotKeyRef)
        isRegistered = status == noErr
        if status != noErr {
            log.error("Raccourci \(name, privacy: .public) indisponible (erreur \(status))")
        }
    }

    /// Faux si macOS a refusé (le raccourci est déjà pris par une autre app : on ne l'écrase pas).
    private(set) var isRegistered = false

    /// Libère le raccourci (changement dans les Réglages).
    func unregister() {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        hotKeyRef = nil
        isRegistered = false
        Self.all[id] = nil
    }

    /// Ancien usage : ⌃⌥C pour la discussion.
    convenience init(action: @escaping () -> Void) {
        self.init(keyCode: kVK_ANSI_C, modifiers: controlKey | optionKey, name: Self.chatDisplayName, onPress: action)
    }

    /// Un seul gestionnaire pour tous les raccourcis : il retrouve lequel a été pressé grâce à son numéro.
    private static func installHandler() {
        guard !handlerInstalled else { return }
        handlerInstalled = true
        var types = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                     EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            guard let event else { return noErr }
            var hotKeyID = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
            let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            MainActor.assumeIsolated {
                guard let hotKey = HotKey.all[hotKeyID.id] else { return }
                if pressed { hotKey.onPress() } else { hotKey.onRelease() }
            }
            return noErr
        }, types.count, &types, nil, nil)
    }
}
