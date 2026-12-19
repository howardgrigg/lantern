import Foundation

public extension SceneDocument {
    /// The six scenes from plan §3, on a 1920×1080 canvas. Used when no
    /// scenes.json exists yet, and as the last resort if every saved copy is
    /// invalid. The app writes this out as scenes.json on first launch.
    static let standard: SceneDocument = {
        let full = PixelRect(x: 0, y: 0, width: 1920, height: 1080)

        let preService = SceneSpec(
            id: .preService, name: "Pre-service", shortcut: "1", audio: .playlist, cameraPreset: nil,
            layers: [
                LayerSpec(id: "background", name: "Background", source: .gradient(["#14202E", "#05080C"]), frame: full),
                LayerSpec(id: "artwork", name: "Background image", source: .image("preservice-background.png"), frame: full),
                LayerSpec(id: "starting", name: "Starting soon", source: .text("Stream starting soon"),
                          frame: PixelRect(x: 160, y: 300, width: 1600, height: 80),
                          text: TextStyle(size: 44, weight: "medium", color: "#FFFFFFB3")),
                LayerSpec(id: "title", name: "Service title", source: .text("{title}"),
                          frame: PixelRect(x: 160, y: 400, width: 1600, height: 130),
                          text: TextStyle(size: 92, weight: "bold")),
                LayerSpec(id: "details", name: "Passage and preacher", source: .text("{passage} · {preacher.name}"),
                          frame: PixelRect(x: 160, y: 545, width: 1600, height: 70),
                          text: TextStyle(size: 44, weight: "regular", color: "#FFFFFFCC")),
                LayerSpec(id: "countdown", name: "Countdown", source: .text("{countdown}"),
                          frame: PixelRect(x: 560, y: 720, width: 800, height: 140),
                          text: TextStyle(size: 110, weight: "semibold", monospacedDigits: true)),
            ])

        let proclaim = SceneSpec(
            id: .proclaimFull, name: "Proclaim full", shortcut: "2", audio: .desk, cameraPreset: nil,
            layers: [
                LayerSpec(id: "black", name: "Black", source: .color("#000000"), frame: full),
                LayerSpec(id: "slides", name: "Slides", source: .slides, frame: full),
            ])

        let band = SceneSpec(
            id: .band, name: "Band", shortcut: "3", audio: .desk, cameraPreset: "band",
            layers: [LayerSpec(id: "camera", name: "Camera", source: .camera, frame: full)])

        let bandLyrics = SceneSpec(
            id: .bandLyrics, name: "Band + lyrics", shortcut: "4", audio: .desk, cameraPreset: "band",
            layers: [
                LayerSpec(id: "camera", name: "Camera", source: .camera, frame: full),
                LayerSpec(id: "bar", name: "Lower-third bar", source: .gradient(["#00000000", "#000000B3"]),
                          frame: PixelRect(x: 0, y: 700, width: 1920, height: 380)),
                LayerSpec(id: "lyrics", name: "Lyrics", source: .slides,
                          crop: NormRect(x: 0.1, y: 0.55, width: 0.8, height: 0.4),
                          frame: PixelRect(x: 288, y: 712, width: 1344, height: 336),
                          key: KeySpec(mode: .luma, threshold: 0.12, softness: 0.25, gain: 1.2)),
            ])

        let sermon = SceneSpec(
            id: .sermon, name: "Sermon", shortcut: "5", audio: .desk, cameraPreset: "sermon",
            layers: [LayerSpec(id: "camera", name: "Camera", source: .camera, frame: full)])

        // Portrait crop from the centre of the camera: 810×1080 is 3:4, which is
        // 0.421875 of a 16:9 frame's width.
        let card = PixelRect(x: 900, y: 280, width: 920, height: 517.5)
        let sermonSlide = SceneSpec(
            id: .sermonSlide, name: "Sermon + slide", shortcut: "6", audio: .desk, cameraPreset: "sermon",
            layers: [
                LayerSpec(id: "background", name: "Background", source: .gradient(["#1B2633", "#0A0F14"]), frame: full),
                LayerSpec(id: "camera", name: "Camera (portrait)", source: .camera,
                          crop: NormRect(x: 0.2890625, y: 0, width: 0.421875, height: 1),
                          frame: PixelRect(x: 0, y: 0, width: 810, height: 1080)),
                LayerSpec(id: "slide", name: "Slide card", source: .slides, frame: card,
                          corners: Quad.tilted(card, degrees: -10).points,
                          cornerRadius: 14,
                          shadow: ShadowSpec(blur: 40, offsetX: 0, offsetY: 24, opacity: 0.55)),
            ])

        return SceneDocument(scenes: [preService, proclaim, band, bandLyrics, sermon, sermonSlide])
    }()
}
