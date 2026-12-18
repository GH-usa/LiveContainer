//
//  TendiesCAML.swift
//  LiveContainerSwiftUI
//
//  Tendies wallpaper support (prototype): parsing of the CAML documents
//  inside a .tendies package's .ca bundles. CAML is Core Animation's own
//  XML serialization: a CALayer tree plus LKState/LKStateTransition
//  elements describing how layer properties change between PosterBoard
//  states (Sleep, Locked, Unlock). This file turns one main.caml into a
//  plain model the renderer builds real CALayers from. Anything outside
//  the supported subset is skipped and logged, never fatal: a wallpaper
//  that half-renders beats one that crashes the Home Screen.
//
//  Removal: delete the Tendies folder and revert the touch points
//  listed in the prototype report.
//

import Foundation
import QuartzCore

/// One parsed main.caml: the layer tree, the property targets each
/// state sets, and the animation each state change uses.
struct TendiesDocument {
    /// The root layer (the .ca bundle's canvas, usually the logical
    /// screen size from index.xml).
    var root: TendiesLayer

    /// State name -> property targets, in document order.
    var states: [String: [TendiesStateValue]] = [:]

    /// State changes in document order; lookup prefers an exact
    /// (from, to) match, then (*, to), then (from, *), then (*, *),
    /// as PosterBoard resolves them.
    var transitions: [TendiesTransition] = []

    /// The animation for changing one property during a state change,
    /// or nil for the renderer's default.
    func animation(from: String, to: String, targetID: String, key: String) -> TendiesAnimationSpec? {
        let ranked = transitions.sorted { lhs, rhs in
            func rank(_ transition: TendiesTransition) -> Int {
                switch (transition.fromState == from, transition.toState == to) {
                case (true, true): return 0
                case (false, true): return 1
                case (true, false): return 2
                case (false, false): return 3
                }
            }
            return rank(lhs) < rank(rhs)
        }
        for transition in ranked {
            guard transition.fromState == from || transition.fromState == "*",
                  transition.toState == to || transition.toState == "*" else {
                continue
            }
            if let element = transition.elements.first(where: { $0.targetID == targetID && $0.key == key }) {
                return element.animation
            }
        }
        return nil
    }
}

/// One layer in a CAML tree. Attributes keep their raw strings; the
/// renderer converts the ones it supports, so an attribute this
/// prototype doesn't know costs nothing but a log line.
struct TendiesLayer {
    var elementName: String
    var attributes: [String: String]
    var contentsSrc: String?
    var colorValue: (red: Double, green: Double, blue: Double, alpha: Double)?
    var sublayers: [TendiesLayer] = []
    var emitterCells: [TendiesEmitterCell] = []
    /// Layer-level <animations> the document declares (looping
    /// keyframe/basic animations PosterBoard runs continuously).
    var animations: [TendiesLayerAnimation] = []

    var id: String? { attributes["id"] }
    var isEmitter: Bool { elementName == "CAEmitterLayer" }
}

/// One layer-level animation from <animations>: a keyframe or
/// basic/spring animation on one keyPath. Values keep their raw
/// strings (numbers, points, image sources) for the renderer to
/// convert per keyPath.
struct TendiesLayerAnimation {
    var type: String = ""
    var keyPath: String = ""
    var duration: Double?
    var beginTime: Double?
    var repeatCount: Double?
    var autoreverses = false
    var fillMode: String?
    var calculationMode: String?
    var fromValue: String?
    var toValue: String?
    var byValue: String?
    var values: [String] = []
    var keyTimes: [Double] = []
    var damping: Double?
    var mass: Double?
    var stiffness: Double?
    var velocity: Double?
}

/// One CAEmitterCell's attributes, raw like the layer's.
struct TendiesEmitterCell {
    var attributes: [String: String]
    var contentsSrc: String?
    /// The cell's <color> element (particle tint), when it
    /// declares one. This belongs to the cell, never to the
    /// emitter layer: writing it onto the layer paints a
    /// near-opaque fullscreen film over the background.
    var colorValue: (red: Double, green: Double, blue: Double, alpha: Double)?
}

/// One property target in a state: set `keyPath` on the layer with
/// `targetID` to `value` (a number for every keyPath the samples use;
/// contents swaps keep their image source).
struct TendiesStateValue {
    var targetID: String
    var keyPath: String
    var number: Double?
    /// The raw value string ("x y" points, rects, colors), for
    /// keyPaths a single number can't carry.
    var rawValue: String?
    var contentsSrc: String?
}

/// One LKStateTransition: the animations used while changing state.
struct TendiesTransition {
    var fromState: String
    var toState: String
    var elements: [Element] = []

    struct Element {
        var targetID: String
        var key: String
        var animation: TendiesAnimationSpec?
    }
}

/// The animation a transition element declares: a spring (the samples'
/// CASpringAnimation) or a plain timed one. Nil fields take the
/// renderer's defaults.
struct TendiesAnimationSpec {
    var isSpring = false
    var duration: Double?
    var damping: Double?
    var mass: Double?
    var stiffness: Double?
    var velocity: Double?
    var fillMode: String?
}

/// Parses CAML. Fail-closed: malformed XML yields nil; unknown
/// elements inside a layer are ignored with a log line.
enum TendiesCAMLParser {
    static func parse(_ data: Data, log: @escaping (String) -> Void) -> TendiesDocument? {
        let delegate = Delegate(log: log)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = false
        guard parser.parse(), let root = delegate.rootLayer else {
            log("tendies: caml parse failed: \(parser.parserError?.localizedDescription ?? "no root layer")")
            return nil
        }
        var document = TendiesDocument(root: root)
        document.states = delegate.states
        document.transitions = delegate.transitions
        return document
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        let log: (String) -> Void
        var rootLayer: TendiesLayer?
        var states: [String: [TendiesStateValue]] = [:]
        var transitions: [TendiesTransition] = []

        private var layerStack: [TendiesLayer] = []
        private var currentState: String?
        private var currentTransition: TendiesTransition?
        private var currentElement: TendiesTransition.Element?
        private var currentStateValue: TendiesStateValue?
        private var currentLayerAnimation: TendiesLayerAnimation?
        private var inAnimationValues = false
        private var inAnimationKeyTimes = false
        private var animationValueSlot: String?
        private var inSublayers = false
        private var inEmitterCells = false

        init(log: @escaping (String) -> Void) {
            self.log = log
        }

        private func assignAnimationSlot(_ raw: String) {
            switch animationValueSlot {
            case "fromValue": currentLayerAnimation?.fromValue = raw
            case "toValue": currentLayerAnimation?.toValue = raw
            case "byValue": currentLayerAnimation?.byValue = raw
            default: break
            }
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String]) {
            switch elementName {
            case "CALayer", "CAEmitterLayer":
                layerStack.append(TendiesLayer(elementName: elementName, attributes: attributeDict))
            case "sublayers":
                inSublayers = true
            case "emitterCells":
                inEmitterCells = true
            case "CAEmitterCell":
                if !layerStack.isEmpty {
                    layerStack[layerStack.count - 1].emitterCells.append(TendiesEmitterCell(attributes: attributeDict))
                }
            case "contents":
                break
            case "CGImage":
                if let src = attributeDict["src"] {
                    if currentStateValue != nil {
                        // A contents swap inside LKStateSetValue:
                        // the image belongs to the state value,
                        // not to whatever layer is on the stack
                        // (the stack is empty or at the root
                        // while states parse).
                        currentStateValue?.contentsSrc = src
                    } else if currentLayerAnimation != nil {
                        currentLayerAnimation?.values.append(src)
                    } else if inEmitterCells, var top = layerStack.last, !top.emitterCells.isEmpty {
                        top.emitterCells[top.emitterCells.count - 1].contentsSrc = src
                        layerStack[layerStack.count - 1] = top
                    } else if !layerStack.isEmpty {
                        layerStack[layerStack.count - 1].contentsSrc = src
                    }
                }
            case "color":
                if !layerStack.isEmpty, let value = attributeDict["value"] {
                    let parts = value.split(separator: " ").compactMap { Double($0) }
                    if parts.count >= 3 {
                        let color = (
                            parts[0], parts[1], parts[2],
                            attributeDict["opacity"].flatMap(Double.init) ?? 1
                        )
                        // Inside <emitterCells> the <color> is the
                        // particle cell's tint. Attaching it to
                        // the layer instead turned the emitter
                        // layers into opaque color films that hid
                        // the background image (2.0.0.7 device
                        // bug: stars over black, no background).
                        if inEmitterCells, var top = layerStack.last, !top.emitterCells.isEmpty {
                            top.emitterCells[top.emitterCells.count - 1].colorValue = color
                            layerStack[layerStack.count - 1] = top
                        } else {
                            layerStack[layerStack.count - 1].colorValue = color
                        }
                    }
                }
            case "LKState":
                currentState = attributeDict["name"]
                if let currentState, states[currentState] == nil {
                    states[currentState] = []
                }
            case "LKStateSetValue":
                currentStateValue = TendiesStateValue(
                    targetID: attributeDict["targetId"] ?? "",
                    keyPath: attributeDict["keyPath"] ?? ""
                )
            case "value":
                if currentStateValue != nil {
                    if let raw = attributeDict["value"] {
                        currentStateValue?.number = Double(raw)
                        currentStateValue?.rawValue = raw
                    }
                    if let src = attributeDict["src"] {
                        currentStateValue?.contentsSrc = src
                    }
                } else if currentLayerAnimation != nil {
                    if animationValueSlot != nil {
                        if let raw = attributeDict["value"] {
                            assignAnimationSlot(raw)
                        } else if let src = attributeDict["src"] {
                            assignAnimationSlot(src)
                        }
                    } else if inAnimationKeyTimes {
                        if let raw = attributeDict["value"], let time = Double(raw) {
                            currentLayerAnimation?.keyTimes.append(time)
                        }
                    } else if let raw = attributeDict["value"] {
                        currentLayerAnimation?.values.append(raw)
                    } else if let src = attributeDict["src"] {
                        currentLayerAnimation?.values.append(src)
                    }
                }
            case "LKStateTransition":
                currentTransition = TendiesTransition(
                    fromState: attributeDict["fromState"] ?? "*",
                    toState: attributeDict["toState"] ?? "*"
                )
            case "LKStateTransitionElement":
                currentElement = TendiesTransition.Element(
                    targetID: attributeDict["targetId"] ?? "",
                    key: attributeDict["key"] ?? ""
                )
            case "animation":
                if currentElement != nil {
                    var spec = TendiesAnimationSpec()
                    spec.isSpring = attributeDict["type"] == "CASpringAnimation"
                    spec.duration = attributeDict["duration"].flatMap(Double.init)
                    spec.damping = attributeDict["damping"].flatMap(Double.init)
                    spec.mass = attributeDict["mass"].flatMap(Double.init)
                    spec.stiffness = attributeDict["stiffness"].flatMap(Double.init)
                    spec.velocity = attributeDict["velocity"].flatMap(Double.init)
                    spec.fillMode = attributeDict["fillMode"]
                    currentElement?.animation = spec
                } else if !layerStack.isEmpty {
                    // A layer-level animation (inside
                    // <animations>): PosterBoard runs these
                    // continuously on the desktop.
                    var animation = TendiesLayerAnimation()
                    animation.type = attributeDict["type"] ?? ""
                    animation.keyPath = attributeDict["keyPath"] ?? ""
                    animation.duration = attributeDict["duration"].flatMap(Double.init)
                    animation.beginTime = attributeDict["beginTime"].flatMap(Double.init)
                    animation.repeatCount = attributeDict["repeatCount"].flatMap(Double.init)
                    animation.autoreverses = TendiesCAMLValue.bool(attributeDict["autoreverses"]) ?? false
                    animation.fillMode = attributeDict["fillMode"]
                    animation.calculationMode = attributeDict["calculationMode"]
                    animation.fromValue = attributeDict["fromValue"]
                    animation.toValue = attributeDict["toValue"]
                    animation.byValue = attributeDict["byValue"]
                    animation.damping = attributeDict["damping"].flatMap(Double.init)
                    animation.mass = attributeDict["mass"].flatMap(Double.init)
                    animation.stiffness = attributeDict["stiffness"].flatMap(Double.init)
                    animation.velocity = attributeDict["velocity"].flatMap(Double.init)
                    currentLayerAnimation = animation
                }
            case "animations":
                break
            case "fromValue", "toValue", "byValue":
                animationValueSlot = elementName
                if let raw = attributeDict["value"] {
                    assignAnimationSlot(raw)
                } else if let src = attributeDict["src"] {
                    assignAnimationSlot(src)
                }
            case "values":
                inAnimationValues = true
            case "keyTimes":
                inAnimationKeyTimes = true
            case "caml", "states", "stateTransitions", "elements", "modules", "scriptComponents":
                break
            default:
                log("tendies: skipping unknown caml element <\(elementName)>")
            }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            switch elementName {
            case "CALayer", "CAEmitterLayer":
                guard let finished = layerStack.popLast() else { return }
                if layerStack.isEmpty {
                    rootLayer = finished
                } else {
                    layerStack[layerStack.count - 1].sublayers.append(finished)
                }
            case "sublayers":
                inSublayers = false
            case "emitterCells":
                inEmitterCells = false
            case "LKState":
                currentState = nil
            case "LKStateSetValue":
                if let value = currentStateValue, let currentState {
                    states[currentState, default: []].append(value)
                }
                currentStateValue = nil
            case "LKStateTransition":
                if let transition = currentTransition {
                    transitions.append(transition)
                }
                currentTransition = nil
            case "LKStateTransitionElement":
                if let element = currentElement {
                    currentTransition?.elements.append(element)
                }
                currentElement = nil
            case "animation":
                if let animation = currentLayerAnimation, !layerStack.isEmpty {
                    layerStack[layerStack.count - 1].animations.append(animation)
                }
                currentLayerAnimation = nil
                inAnimationValues = false
                inAnimationKeyTimes = false
            case "values":
                inAnimationValues = false
            case "keyTimes":
                inAnimationKeyTimes = false
            case "fromValue", "toValue", "byValue":
                animationValueSlot = nil
            default:
                break
            }
            _ = inSublayers
        }
    }
}

/// Conversions from CAML's attribute strings. Every one returns nil
/// for text it can't read, so the renderer skips that property
/// instead of guessing.
enum TendiesCAMLValue {
    static func number(_ raw: String?) -> Double? {
        raw.flatMap(Double.init)
    }

    static func bool(_ raw: String?) -> Bool? {
        switch raw {
        case "1", "true", "YES": return true
        case "0", "false", "NO": return false
        default: return nil
        }
    }

    static func point(_ raw: String?) -> CGPoint? {
        guard let parts = numbers(raw), parts.count >= 2 else { return nil }
        return CGPoint(x: parts[0], y: parts[1])
    }

    static func size(_ raw: String?) -> CGSize? {
        guard let parts = numbers(raw), parts.count >= 2 else { return nil }
        return CGSize(width: parts[0], height: parts[1])
    }

    static func rect(_ raw: String?) -> CGRect? {
        guard let parts = numbers(raw), parts.count >= 4 else { return nil }
        return CGRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
    }

    /// CAML names contents gravity with the same strings
    /// CALayerContentsGravity uses; anything else returns nil so
    /// the renderer falls back to its default.
    static func contentsGravity(_ raw: String?) -> CALayerContentsGravity? {
        guard let raw else { return nil }
        let gravity = CALayerContentsGravity(rawValue: raw)
        switch gravity {
        case .resize, .resizeAspect, .resizeAspectFill, .center, .top, .bottom,
             .left, .right, .topLeft, .topRight, .bottomLeft, .bottomRight:
            return gravity
        default:
            return nil
        }
    }

    private static func numbers(_ raw: String?) -> [Double]? {
        raw?.split(separator: " ").compactMap { Double($0) }
    }

    /// Parses CAML's transform string ("rotate(0deg) rotate(0deg, 0, 1, 0)
    /// scale(1, 1) translate(0, 0)" and friends) plus the separate
    /// transform.rotation.x/y/z attributes into one CATransform3D.
    /// Unknown functions are skipped with a log line. With
    /// `flipY` the authored y-up transform is mirrored into
    /// y-down space: z-rotations and y-translations negate, so
    /// the visual result matches the authored one.
    static func transform(attributes: [String: String], flipY: Bool = false, log: (String) -> Void) -> CATransform3D {
        var result = CATransform3DIdentity
        if let raw = attributes["transform"] {
            for part in raw.split(separator: ")") {
                let trimmed = part.trimmingCharacters(in: .whitespaces)
                guard let open = trimmed.firstIndex(of: "(") else { continue }
                let name = String(trimmed[..<open]).trimmingCharacters(in: .whitespaces)
                let args = trimmed[trimmed.index(after: open)...]
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                func angle(_ text: String) -> Double {
                    Double(text.replacingOccurrences(of: "deg", with: "")) ?? 0
                }
                switch name {
                case "rotate":
                    if args.count >= 4 {
                        let axisY = Double(args[2]) ?? 0
                        let axisZ = Double(args[3]) ?? 0
                        result = CATransform3DRotate(result, angle(args[0]) * .pi / 180,
                                                     Double(args[1]) ?? 0,
                                                     flipY ? -axisY : axisY,
                                                     flipY ? -axisZ : axisZ)
                    } else if let first = args.first {
                        result = CATransform3DRotate(result, angle(first) * .pi / 180 * (flipY ? -1 : 1), 0, 0, 1)
                    }
                case "scale":
                    let x = args.first.flatMap(Double.init) ?? 1
                    let y = args.count > 1 ? Double(args[1]) ?? x : x
                    result = CATransform3DScale(result, x, y, 1)
                case "translate":
                    let x = args.first.flatMap(Double.init) ?? 0
                    let y = args.count > 1 ? Double(args[1]) ?? 0 : 0
                    result = CATransform3DTranslate(result, x, flipY ? -y : y, 0)
                case "matrix":
                    log("tendies: caml matrix() transform not supported, skipped")
                default:
                    if !name.isEmpty {
                        log("tendies: unknown caml transform \(name)(), skipped")
                    }
                }
            }
        }
        if let x = number(attributes["transform.rotation.x"]), x != 0 {
            result = CATransform3DRotate(result, x, 1, 0, 0)
        }
        if let y = number(attributes["transform.rotation.y"]), y != 0 {
            result = CATransform3DRotate(result, flipY ? -y : y, 0, 1, 0)
        }
        if let z = number(attributes["transform.rotation.z"]), z != 0 {
            result = CATransform3DRotate(result, flipY ? -z : z, 0, 0, 1)
        }
        return result
    }
}
