import SwiftUI
import TranslatorCore

struct MemoryCanvas: View {
    @Bindable var editor: MemoryEditorModel
    @State private var images: [UUID: CGImage] = [:]
    @State private var dragStart: MemoryPose?
    @GestureState private var zoom: CGFloat = 1
    @GestureState private var rotation = Angle.zero

    private var scene: MemoryScene { editor.draft.scene }
    private var selected: MemoryLayer? { scene.selectedLayer }

    var body: some View {
        let visible = scene.visible
        let ids = visible.map(\.appearance.id)
        ZStack {
            RoundedRectangle(cornerRadius: 9).fill(.quaternary)
            if visible.isEmpty {
                Label(scene.mode == .text ? "Text card" : "Choose an image below", systemImage: "photo")
                    .foregroundStyle(.secondary)
            } else {
                Canvas { context, size in
                    var frame = scene
                    frame.editSelected {
                        $0.pose.scale = min(3, max(0.1, $0.pose.scale * zoom))
                        $0.pose.angle += rotation.degrees
                    }
                    context.withCGContext { cg in
                        cg.translateBy(x: 0, y: size.height)
                        cg.scaleBy(x: 1, y: -1)
                        MemoryRenderer.draw(frame, images: images, in: cg, size: size, flipped: true)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 9))
            }
        }
        .aspectRatio(MemoryRenderer.aspect, contentMode: .fit)
        .overlay {
            RoundedRectangle(cornerRadius: 9).stroke(.secondary.opacity(0.4), lineWidth: 1)
        }
        .contentShape(Rectangle())
        .focusable()
        .accessibilityLabel("Memory scene")
        .accessibilityValue(visible.map(\.picture.title).joined(separator: ", "))
        .onMoveCommand { direction in
            let dx: Double = direction == .left ? -0.02 : direction == .right ? 0.02 : 0
            let dy: Double = direction == .up ? -0.02 : direction == .down ? 0.02 : 0
            editor.draft.update { $0.editSelected { $0.pose.move(x: $0.pose.x + dx, y: $0.pose.y + dy, snap: false) } }
        }
        .gesture(DragGesture(minimumDistance: 4).onChanged { value in
            guard let selected, visible.contains(where: { $0.id == selected.id }) else { return }
            let start = dragStart ?? selected.pose
            let first = dragStart == nil
            dragStart = start
            let size = value.startLocation
            let width = max(1, canvasWidth)
            let height = width / MemoryRenderer.aspect
            editor.draft.update({
                $0.editSelected {
                    $0.pose.move(x: start.x + (value.location.x - size.x) / width,
                                 y: start.y + (value.location.y - size.y) / height, snap: editor.snap)
                }
            }, recording: first)
        }.onEnded { _ in dragStart = nil })
        .simultaneousGesture(MagnifyGesture().updating($zoom) { value, state, _ in state = value.magnification }
            .onEnded { value in
                editor.draft.update { $0.editSelected { $0.pose.scale = min(3, max(0.1, $0.pose.scale * value.magnification)) } }
            })
        .simultaneousGesture(RotateGesture().updating($rotation) { value, state, _ in state = value.rotation }
            .onEnded { value in
                editor.draft.update { $0.editSelected { $0.pose.angle = ($0.pose.angle + value.rotation.degrees).remainder(dividingBy: 360) } }
            })
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { canvasWidth = $0 }
        .task(id: ids) {
            let previous = images
            let loaded = await Task.detached(priority: .userInitiated) {
                var cache: [UUID: CGImage] = [:]
                for layer in visible {
                    let picture = layer.appearance
                    cache[picture.id] = previous[picture.id] ?? (try? MemoryRenderer.image(picture.data, side: 800))
                }
                return cache
            }.value
            if !Task.isCancelled { images = loaded }
        }
    }

    @State private var canvasWidth: CGFloat = 1
}

struct MemoryLayerControls: View {
    @Bindable var editor: MemoryEditorModel
    @State private var dragging = false
    private var scene: MemoryScene { editor.draft.scene }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Picker("Layer", selection: Binding(
                    get: { scene.selected }, set: { if let id = $0 { editor.selectLayer(id) } }
                )) {
                    ForEach(scene.visible) { layer in
                        Text(layer.id == scene.place?.id ? "Place" : layer.picture.title).tag(Optional(layer.id))
                    }
                }
                .frame(maxWidth: 210)
                Button { editor.draft.update { $0.reorder(by: -1) } } label: { Image(systemName: "square.2.layers.3d.bottom.filled") }
                    .help("Move back")
                Button { editor.draft.update { $0.reorder(by: 1) } } label: { Image(systemName: "square.2.layers.3d.top.filled") }
                    .help("Move forward")
                Button { editor.draft.update { $0.removeSelected() } } label: { Image(systemName: "trash") }
                    .help("Remove layer")
            }
            if let layer = scene.selectedLayer {
                slider("Scale", \.scale, 0.1...3)
                slider("Rotation", \.angle, -180...180)
                slider("Crop", \.crop, 0...0.44)
                HStack {
                    Toggle("Flip", isOn: toggle(\.mirrored))
                    Toggle("Shadow", isOn: toggle(\.shadow))
                    Toggle("Snap", isOn: $editor.snap)
                }
                if layer.id != scene.place?.id {
                    HStack {
                        Button("Isolate Object") { editor.isolate() }.disabled(editor.findingObjects)
                        if editor.findingObjects { ProgressView().controlSize(.small) }
                        if layer.cutout != nil { Button("Use Original") { editor.setMask(nil) } }
                    }
                    if editor.masks.count > 1 {
                        ScrollView(.horizontal) {
                            HStack {
                                ForEach(editor.masks) { mask in
                                    Button { editor.setMask(mask) } label: {
                                        MemoryThumbnail(data: mask.data).frame(width: 62, height: 56)
                                    }.help(mask.title)
                                }
                            }
                        }
                    }
                }
            }
        }
        .controlSize(.small)
    }

    private func slider(_ label: String, _ path: WritableKeyPath<MemoryPose, Double>,
                        _ range: ClosedRange<Double>) -> some View {
        Slider(value: Binding(get: { scene.selectedLayer?.pose[keyPath: path] ?? 0 }, set: { value in
            editor.draft.update({ $0.editSelected { $0.pose[keyPath: path] = value } }, recording: !dragging)
            dragging = true
        }), in: range, onEditingChanged: { if !$0 { dragging = false } }) {
            Text(label).frame(width: 66, alignment: .trailing)
        }
    }

    private func toggle(_ path: WritableKeyPath<MemoryPose, Bool>) -> Binding<Bool> {
        Binding(get: { scene.selectedLayer?.pose[keyPath: path] ?? false },
                set: { value in editor.draft.update { $0.editSelected { $0.pose[keyPath: path] = value } } })
    }
}

struct MemoryThumbnail: View {
    let data: Data
    @State private var image: CGImage?
    var body: some View {
        Group {
            if let image { Image(decorative: image, scale: 1).resizable().scaledToFit() }
            else { ProgressView().controlSize(.small) }
        }
        .task(id: data) {
            let loaded = await Task.detached { try? MemoryRenderer.image(data, side: 320) }.value
            if !Task.isCancelled { image = loaded }
        }
    }
}
