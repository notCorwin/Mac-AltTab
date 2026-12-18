#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

guard (2...3).contains(CommandLine.arguments.count) else {
    fputs("Usage: generate-icon.swift <output.iconset> [source.svg]\n", stderr)
    exit(1)
}

let defaultIcon = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .appendingPathComponent("assets/icon.svg")
let iconURL = CommandLine.arguments.count == 3
    ? URL(fileURLWithPath: CommandLine.arguments[2]) : defaultIcon
guard let icon = NSImage(contentsOf: iconURL), icon.isValid else {
    fputs("Could not load app icon at \(iconURL.path)\n", stderr)
    exit(1)
}

let iconsetURL = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: iconsetURL, withIntermediateDirectories: true)

func renderIcon(_ icon: NSImage, pixels: Int) throws -> Data {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixels,
        pixelsHigh: pixels,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ), let context = NSGraphicsContext(bitmapImageRep: rep) else {
        throw CocoaError(.fileWriteUnknown)
    }

    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = context

    let rect = CGRect(x: 0, y: 0, width: pixels, height: pixels)
    context.cgContext.clear(rect)
    icon.draw(in: rect)

    guard let data = rep.representation(using: .png, properties: [:]) else {
        throw CocoaError(.fileWriteUnknown)
    }
    return data
}

for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let suffix = scale == 2 ? "@2x" : ""
        let name = "icon_\(size)x\(size)\(suffix).png"
        try renderIcon(icon, pixels: size * scale).write(to: iconsetURL.appendingPathComponent(name))
    }
}
