import AppKit

/// Use a nested modal panel: NSMenu action dispatch is unreliable inside the annotation modal loop.
final class AnnotationValuePicker: ModalDialog {
  var values: [CGFloat] = []
  var chosen: CGFloat?
  func run(
    values: [CGFloat], unit: String, title: String, current: CGFloat, anchor: NSView,
    onPresented: ((NSWindow, [NSButton]) -> Void)? = nil
  ) -> CGFloat? {
    self.values = values
    let width = CGFloat(values.count) * 62 + 18
    makeWindow(width: width, height: 88)
    window.isReleasedWhenClosed = false
    let root = installDesignRoot(window, headerHeight: 0, showClose: false)
    root.addSubview(designLabel(title, NSRect(x: 12, y: 54, width: width - 60, height: 22), size: 12, weight: .medium))
    let cancel = styledButton(
      "", symbol: "xmark", role: .quiet, frame: NSRect(x: width - 38, y: 52, width: 26, height: 26), target: self,
      action: #selector(cancel))
    cancel.keyEquivalent = "\u{1b}"
    cancel.toolTip = L("common.closeWindow")
    root.addSubview(cancel)
    var buttons: [NSButton] = []
    for (i, value) in values.enumerated() {
      let button = styledButton(
        "\(Int(value)) \(unit)", role: value == current ? .primary : .secondary,
        frame: NSRect(x: 12 + CGFloat(i) * 62, y: 12, width: 56, height: 32), target: self,
        action: #selector(selectValue(_:)))
      button.tag = i
      if value == current { button.keyEquivalent = "\r" }
      root.addSubview(button)
      buttons.append(button)
    }
    let frame = anchor.window?.convertToScreen(anchor.convert(anchor.bounds, to: nil)) ?? .zero
    let visible =
      anchor.window?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
    window.setFrameOrigin(
      NSPoint(x: max(visible.minX, min(frame.minX, visible.maxX - width)), y: max(visible.minY, frame.minY - 94)))
    prepareScreenshotPanel(window)
    onPresented?(window, buttons)
    // runModal centers a window that is not visible yet.
    window.makeKeyAndOrderFront(nil)
    NSApp.runModal(for: window)
    window.orderOut(nil)
    return chosen
  }
  @objc func selectValue(_ sender: NSButton) {
    guard values.indices.contains(sender.tag) else { return }
    chosen = values[sender.tag]
    NSApp.stopModal()
  }
}

enum AnnotationCloseChoice { case save, discard, cancel }
final class AnnotationCloseDialog: ModalDialog {
  var choice = AnnotationCloseChoice.cancel
  func run() -> AnnotationCloseChoice {
    makeWindow(width: 510, height: 200)
    let root = installDesignRoot(window, headerHeight: 0, showClose: false)
    root.addSubview(
      designLabel(
        L("annotations.saveAnnotationChanges"), NSRect(x: 28, y: 140, width: 454, height: 32), size: 20,
        weight: .semibold))
    root.addSubview(
      designLabel(
        L("annotations.annotationsCropNotSaved"), NSRect(x: 28, y: 98, width: 454, height: 28), size: 12,
        color: AppPalette.secondary))
    let cancel = styledButton(
      L("common.cancel"), role: .quiet, frame: NSRect(x: 28, y: 24, width: 100, height: 34), target: self,
      action: #selector(cancel))
    cancel.keyEquivalent = "\u{1b}"
    root.addSubview(cancel)
    root.addSubview(
      styledButton(
        L("annotations.discardChanges"), frame: NSRect(x: 174, y: 24, width: 172, height: 34), target: self,
        action: #selector(discard)))
    let save = styledButton(
      L("common.save"), role: .primary, frame: NSRect(x: 362, y: 24, width: 120, height: 34), target: self,
      action: #selector(save))
    save.keyEquivalent = "\r"
    root.addSubview(save)
    presentScreenshotPanel(window)
    guard runModal(export: "annotation-close") else { return .cancel }
    return choice
  }
  @objc func save() {
    choice = .save
    NSApp.stopModal()
  }
  @objc func discard() {
    choice = .discard
    NSApp.stopModal()
  }
}
