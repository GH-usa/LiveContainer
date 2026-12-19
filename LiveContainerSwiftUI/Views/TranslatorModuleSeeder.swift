//
//  TranslatorModuleSeeder.swift
//  LiveContainerSwiftUI
//

import Foundation

/// Seeds the bundled original SideStoreTranslator module
/// into Tweaks on first launch (2.0.0.12), so a fresh
/// install has SideStore 汉化 without a manual import. The
/// bundled bytes are Jonny's original module, untouched;
/// the tweak signing sweep signs the seeded copy like any
/// imported module. An existing file is never overwritten:
/// a copy the person updated, replaced, or disabled
/// (`.disabled`) all count as theirs to keep.
enum TranslatorModuleSeeder {
    static func seedIfAbsent() {
        guard ZCSideStoreSupport.isAvailable else {
            return
        }
        let fm = FileManager.default
        let destination = LCPath.tweakPath.appendingPathComponent("SideStoreTranslator.dylib")
        let disabled = LCPath.tweakPath.appendingPathComponent("SideStoreTranslator.dylib\(LCTweakItem.disabledSuffix)")
        guard !fm.fileExists(atPath: destination.path),
              !fm.fileExists(atPath: disabled.path) else {
            return
        }
        // Frameworks/, not a bundle resource (2.0.0.21):
        // install signing gives the bundled copy the host
        // team there, which is what the bootstrap's fallback
        // loads when the seeded copy is refused.
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Frameworks/SideStoreTranslator.dylib")
        guard fm.fileExists(atPath: bundled.path) else {
            LCUtils.zcLog("translator seed: bundled module missing, skipped")
            return
        }
        do {
            try fm.createDirectory(at: LCPath.tweakPath, withIntermediateDirectories: true)
            try fm.copyItem(at: bundled, to: destination)
            LCUtils.zcLog("translator seed: original module seeded into Tweaks")
        } catch {
            LCUtils.zcLog("translator seed failed: \(error.localizedDescription)")
        }
    }
}
