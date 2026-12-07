import AppKit
import Foundation

/// Native macOS NSEvent keyboard monitor using physical virtual keyCodes (zero Option dead-key or IME issues).
@MainActor
final class KeyboardMonitor {
    private var monitor: Any?
    private weak var store: AppStore?
    private weak var typography: TypographySettings?

    init(store: AppStore, typography: TypographySettings) {
        self.store = store
        self.typography = typography
        install()
    }

    deinit {
        if let m = monitor {
            NSEvent.removeMonitor(m)
        }
    }

    private func isNativeTextFieldFocused() -> Bool {
        guard let responder = NSApp.keyWindow?.firstResponder else { return false }
        return responder is NSText || responder is NSTextView
    }

    private func install() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self, let store = self.store, let typo = self.typography else {
                return event
            }
            // Let native macOS modal windows (NSAlert, NSOpenPanel, etc.) handle Return/Esc normally
            if NSApp.modalWindow != nil {
                return event
            }
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            let code = event.keyCode

            // 1. Escape: close active sheet/HUD or force-exit WKWebView edit mode
            if code == 53 {
                if store.showInPageFind {
                    store.closeInPageFind()
                    return nil
                }
                if store.activeModal != .none {
                    store.activeModal = .none
                    return nil
                }
                if store.isEditingReader {
                    store.requestExitReaderEdit()
                    return nil
                }
                if self.isNativeTextFieldFocused() {
                    NSApp.keyWindow?.makeFirstResponder(nil)
                    return nil
                }
                return event
            }

            // If a modal/sheet is open, let modal inputs handle keys normally
            if store.activeModal != .none {
                return event
            }

            // 2. Command shortcuts
            if flags == .command {
                switch code {
                case 40: // Cmd+K -> FTS5 Quick Jump
                    store.openQuickJump()
                    return nil
                case 45: // Cmd+N -> New Article
                    store.openNewArticle()
                    return nil
                case 3: // Cmd+F -> In-Page Find
                    store.openInPageFind()
                    return nil
                case 5: // Cmd+G -> Next Find Match
                    if store.showInPageFind {
                        store.findNextInPage()
                        return nil
                    }
                case 24: // Cmd+= / Cmd++ -> Zoom In
                    typo.zoomIn()
                    return nil
                case 27: // Cmd+- -> Zoom Out
                    typo.zoomOut()
                    return nil
                case 29: // Cmd+0 -> Reset Zoom
                    typo.resetZoom()
                    return nil
                case 51: // Cmd+Backspace -> Delete current card / node
                    if !store.isEditingReader && !self.isNativeTextFieldFocused() {
                        store.requestDeleteNode()
                        return nil
                    }
                case 6: // Cmd+Z -> Undo (when not editing text)
                    if !store.isEditingReader && !self.isNativeTextFieldFocused() {
                        store.undoLast()
                        return nil
                    }
                default:
                    break
                }
            }

            // Cmd+Shift+F -> Focus Sidebar Tree Search
            if flags == [.command, .shift] && code == 3 {
                store.focusTreeSearch()
                return nil
            }

            // Cmd+Shift+G -> Previous Find Match
            if flags == [.command, .shift] && code == 5 && store.showInPageFind {
                store.findPrevInPage()
                return nil
            }

            // Cmd+Shift+Q -> SuperMemo References
            if flags == [.command, .shift] && code == 12 {
                store.openReferences()
                return nil
            }

            // Ctrl+F7 -> Classic SuperMemo Reading Point
            if (flags == .control || flags == .command) && code == 98 {
                store.triggerSetReadingPoint()
                return nil
            }

            // 3. Option (Alt) SuperMemo shortcuts — immune to macOS Option special chars!
            if flags == .option {
                switch code {
                case 7: // Option+X -> Extract
                    store.triggerExtract()
                    return nil
                case 6: // Option+Z -> Cloze
                    store.triggerCloze()
                    return nil
                case 15: // Option+R -> Reading Point
                    store.triggerSetReadingPoint()
                    return nil
                case 5: // Option+G -> Jump to Reading Point
                    store.triggerJumpReadingPoint()
                    return nil
                case 8: // Option+C -> Locate in Knowledge Tree
                    store.locateCurrentInTree()
                    return nil
                case 123: // Option+Left -> History Back
                    store.navigateBack()
                    return nil
                case 124: // Option+Right -> History Forward
                    store.navigateForward()
                    return nil
                case 126: // Option+Up -> Parent Node
                    store.goToParent()
                    return nil
                case 35: // Option+P -> Priority HUD
                    store.openPriorityHUD()
                    return nil
                case 2: // Option+D -> Dismiss (stay on page)
                    store.dismissCurrent()
                    return nil
                case 38: // Option+J -> Postpone Topic 1 day
                    store.topicAction("postpone")
                    return nil
                case 12: // Option+Q -> Back to Queue Head
                    store.refreshQueueFast(selectHead: true)
                    store.notify("已回到复习队列")
                    return nil
                case 1: // Option+S -> SuperMemo References
                    store.openReferences()
                    return nil
                default:
                    break
                }
            }

            if flags == [.option, .shift] && code == 15 {
                store.clearReadingPoint()
                return nil
            }

            // Never intercept plain typing keys while editing
            if store.isEditingReader || self.isNativeTextFieldFocused() {
                return event
            }

            // 4. Plain review shortcuts (no modifiers)
            if flags.isEmpty {
                if code == 14 { // E -> Enter Reader Edit Mode
                    store.requestStartReaderEdit()
                    return nil
                }
                if code == 36 || code == 76 { // Return / NumpadEnter
                    store.handleEnterKey()
                    return nil
                }
                if code == 49 { // Space -> Flip Item Answer
                    if store.activeDetail?.node.node_type == "item" {
                        store.showAnswer.toggle()
                        return nil
                    }
                }
                // Digits 0..5 for Item grading
                if store.isCurrentItemInQueue && store.showAnswer {
                    let digitMap: [UInt16: Int] = [29: 0, 18: 1, 19: 2, 20: 3, 21: 4, 23: 5]
                    if let d = digitMap[code] {
                        if store.settings.grading_mode == "0-5" {
                            store.reviewItem(gradeRaw: d)
                            return nil
                        } else if (1...4).contains(d) {
                            let m14 = [1: 1, 2: 3, 3: 4, 4: 5]
                            if let mapped = m14[d] {
                                store.reviewItem(gradeRaw: mapped)
                                return nil
                            }
                        }
                    }
                }
            }

            return event
        }
    }
}
