/// Which microphone this Mac should use by default. macOS cuts off a
/// MacBook's own microphone while the lid is closed but leaves it chosen, so
/// apps would record silence.
public enum InputChoice: Equatable, Sendable {
    /// This Mac's own microphone, the other Mac's, or one the user connected.
    case builtIn, retarget, other

    /// The other Mac's while the lid is closed and it can be heard, this Mac's
    /// own otherwise. One the user connected (AirPods, say) is left alone, and
    /// so is any choice on a Mac without a lid (nil).
    public static func wanted(current: InputChoice, lidClosed: Bool?, connected: Bool) -> InputChoice {
        guard let lidClosed, current != .other else { return current }
        return lidClosed && connected ? .retarget : .builtIn
    }

    /// Whether apps should see the other Mac's microphone: while it can be
    /// heard and this Mac's own is cut off, or there is no lid to go by. An app
    /// recording from it keeps it until it is done.
    public static func isOffered(lidClosed: Bool?, connected: Bool, inUse: Bool) -> Bool {
        connected && lidClosed != false || inUse
    }
}
