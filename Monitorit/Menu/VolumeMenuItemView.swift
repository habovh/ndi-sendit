// VolumeMenuItemView.swift
// Menu row with a volume slider and a level meter for one source.

import AppKit

final class VolumeMenuItemView: NSView {
    private let slider = NSSlider()
    private let meter = NSLevelIndicator()
    private let onChange: (Float) -> Void

    init(volume: Float, onChange: @escaping (Float) -> Void) {
        self.onChange = onChange
        super.init(frame: NSRect(x: 0, y: 0, width: 260, height: 44))

        let icon = NSImageView(image: NSImage(systemSymbolName: "speaker.wave.2", accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = .secondaryLabelColor

        slider.minValue = 0
        slider.maxValue = 1
        slider.floatValue = volume
        slider.isContinuous = true
        slider.target = self
        slider.action = #selector(sliderChanged)
        slider.setAccessibilityLabel("Volume")

        meter.levelIndicatorStyle = .continuousCapacity
        meter.minValue = 0
        meter.maxValue = 1
        meter.warningValue = 0.85
        meter.criticalValue = 0.97
        meter.doubleValue = 0
        meter.setAccessibilityLabel("Level")

        for view in [icon, slider, meter] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            icon.centerYAnchor.constraint(equalTo: slider.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),

            slider.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            slider.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            slider.topAnchor.constraint(equalTo: topAnchor, constant: 4),

            meter.leadingAnchor.constraint(equalTo: slider.leadingAnchor),
            meter.trailingAnchor.constraint(equalTo: slider.trailingAnchor),
            meter.topAnchor.constraint(equalTo: slider.bottomAnchor, constant: 4),
            meter.heightAnchor.constraint(equalToConstant: 6),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Peak level 0…1 (linear). Shown on a -60…0 dB scale.
    func showLevel(_ peak: Float) {
        let db = 20 * log10(max(peak, 1e-6))
        meter.doubleValue = Double(min(max((db + 60) / 60, 0), 1))
    }

    @objc private func sliderChanged() {
        onChange(slider.floatValue)
    }
}
