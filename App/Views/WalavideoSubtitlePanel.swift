import AVFoundation
import SwiftUI
import WalavideoCore

/// The panel reads the selected object's source-time subtitle through the shared edit target.
/// Both rows share one time axis: a subtitle's block and the waveform sit at the subtitle's own source-time range.
struct WalavideoSubtitlePanel: View {
    @Bindable var model: EditorModel
    let objectID: UUID
    @State private var activeCue: Int?
    @State private var dragging: Int?
    @State private var draggingAudio = false
    @State private var dragStart: Double?
    /// Where the pointer holds a subtitle row boundary; the text moves when the drag ends.
    @State private var textDrag: (index: Int, time: Double)?
    /// The selected boundary is the one at this source time, so adding or removing others keeps it.
    @State private var selectedBoundaryTime: Double?
    /// The source plays here on its own time, apart from the space's timeline.
    @State private var player = SubtitleSourcePlayer()
    /// Playing scrolls to the subtitle being played until the person scrolls; playing again follows again.
    @State private var followsPlaying = true
    /// How far the horizontal scroll has gone, kept out of the view's state so scrolling does not redraw it.
    @State private var scrollProbe = SubtitleScrollProbe()
    @State private var scrollPosition = ScrollPosition(x: 0)
    /// The panel's own zoom of the time axis; 1 is the width the rows had before zoom existed.
    @State private var zoom: CGFloat = 1
    /// What a pinch holds still: the zoom it began at, and the time and place under the pointer.
    @State private var pinch: (zoom: CGFloat, time: Double, screenX: CGFloat)?
    /// Where the scissors shows in the subtitle row: the character gap nearest to the pointer.
    @State private var scissorsGap: (cue: Int, position: Int, time: Double)?
    /// Where the pointer is over the audio row, which shows a line and the scissors.
    @State private var audioHoverX: CGFloat?
    /// The width the rows scroll in, read from the view so the toolbar's zoom buttons and the rows share one axis.
    @State private var viewportWidth: CGFloat = 0
    @FocusState private var focus: Focus?

    /// Positions along the time axis, kept while the axis scrolls or the view that moves a handle moves.
    private let axisSpace = "walavideoSubtitleAxis"

    private enum Focus { case subtitle }

    private let splitGap: CGFloat = 4
    private let splitRadius: CGFloat = 4
    private let handleWidth: CGFloat = 28
    /// The subtitle row is one line high; the audio row takes the rest, and the waveform in it keeps its own height.
    private let subtitleRowHeight: CGFloat = 32
    private let waveformHeight: CGFloat = 96
    /// An arrow key with Option moves this many frames; without it, one.
    private let coarseStep = 10
    /// The waveform is drawn in tiles of this width, only those on screen.
    private let tileWidth: CGFloat = 1024
    /// Zoom stops at the timeline's widest zoom, or at this width for a very long source.
    private let widestAxis: CGFloat = 1_000_000

    /// The time axis for one zoom: what it spans, and the range zoom can take.
    private struct Axis {
        let duration: Double
        let viewport: CGFloat
        let reference: CGFloat
        let range: ClosedRange<CGFloat>
        let magnification: CGFloat
        var width: CGFloat { max(viewport, reference * magnification) }
    }

    var body: some View {
        if let object = WalavideoAPI.object(objectID).value(in: model.project), let media = object.media {
            let waveform = model.waveform(for: object)
            let duration = model.mediaDurationSeconds(for: media)
                ?? waveform.map { Double($0.peaks.count) * $0.binDuration }
            if let duration, duration.isFinite, duration > 0 {
                let subtitle = object.mediaParamsValue.subtitle
                let parsed = SubtitleText.cues(subtitle)
                let cues = parsed.isEmpty ? [SubtitleText.Cue(range: 0..<duration, text: subtitle)] : parsed
                let viewport = viewportWidth
                let reference = max(viewport, CGFloat(duration * 80), CGFloat(cues.reduce(0) { $0 + $1.text.count } * 24))
                let widest = min(CGFloat(duration * max(1, model.project.settings.frameRate)) * TimelineLayout.maxPxPerFrame, widestAxis)
                let range = (viewport / reference)...max(1, widest / reference)
                let axis = Axis(duration: duration, viewport: viewport, reference: reference, range: range,
                                magnification: min(range.upperBound, max(range.lowerBound, zoom)))
                let width = axis.width
                GeometryReader { geometry in
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) {
                        VStack(spacing: 12) {
                            subtitleArea(cues: cues, waveform: waveform, duration: duration, width: width, proxy: proxy)
                                .frame(height: subtitleRowHeight)
                            waveformArea(cues: cues, waveform: waveform, duration: duration, width: width)
                                .frame(maxHeight: .infinity)
                        }
                        .frame(width: width, height: geometry.size.height)
                        .coordinateSpace(.named(axisSpace))
                        .defaultFocus($focus, .subtitle)
                        .simultaneousGesture(MagnifyGesture()
                            .onChanged { value in
                                if pinch == nil {
                                    pinch = (axis.magnification, Double(value.startLocation.x / width) * duration,
                                             value.startLocation.x - scrollProbe.offset)
                                }
                                if let start = pinch {
                                    setZoom(start.zoom * value.magnification, holding: start.time, at: start.screenX, axis: axis)
                                }
                            }
                            .onEnded { _ in pinch = nil })
                        // Keys no row or button uses reach these from whichever one has focus.
                        .onKeyPress(.space, phases: [.down]) { press in
                            guard press.modifiers.isDisjoint(with: [.command, .option, .control, .shift]) else { return .ignored }
                            if player.isPlaying { player.stop() } else { play(media) }
                            return .handled
                        }
                        .onKeyPress(.delete) {
                            guard let time = selectedBoundaryTime,
                                  let index = boundaries(cues).first(where: { cues[$0].range.upperBound == time })
                            else { return .ignored }
                            removeBoundary(afterCueAt: index, at: time)
                            return .handled
                        }
                    }
                    .scrollPosition($scrollPosition)
                    .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.x } action: { _, offset in
                        scrollProbe.offset = offset
                    }
                    .onScrollPhaseChange { _, phase in
                        if phase == .interacting { followsPlaying = false }
                    }
                }
                }
                // A time axis keeps its direction in right-to-left languages.
                .environment(\.layoutDirection, .leftToRight)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { viewportWidth = $0 }
                .padding()
                .toolbar {
                    ToolbarItemGroup {
                        Button { play(media) } label: { Label(WStrings.play, systemImage: "play.fill") }
                            .help(WStrings.play)
                            .disabled(player.isPlaying)
                        Button { player.stop() } label: { Label(WStrings.stop, systemImage: "stop.fill") }
                            .help(WStrings.stop)
                            .disabled(!player.isPlaying)
                    }
                    ToolbarItem { zoomControls(axis: axis) }
                }
                .onDisappear {
                    player.stop()
                    if dragging != nil {
                        let hadAudioDrag = draggingAudio
                        dragging = nil
                        draggingAudio = false
                        dragStart = nil
                        textDrag = nil
                        if hadAudioDrag {
                            model.endEditGesture(actionName: WStrings.moveSubtitleBoundary)
                        }
                    }
                }
            }
        }
    }

    private func play(_ media: MediaRef) {
        if let url = model.resolvedURL(for: media) { player.play(url) }
    }

    // MARK: Zoom

    /// The timeline's zoom controls, in the toolbar: zoom out, the zoom itself (resets it), zoom in.
    private func zoomControls(axis: Axis) -> some View {
        let shown = Double(axis.magnification).formatted(.number.precision(.fractionLength(1)))
        return ControlGroup {
            Button {
                zoomAroundCenter(axis.magnification / 1.25, axis: axis)
            } label: {
                Label(WStrings.zoomOut, systemImage: "minus.magnifyingglass")
            }
            .help(WStrings.zoomOut)

            Button {
                zoomAroundCenter(1, axis: axis)
            } label: {
                Text("\(shown)×").monospacedDigit()
            }
            .help(WStrings.resetZoom)
            .accessibilityLabel(WStrings.zoom)
            .accessibilityValue(WStrings.valueTimes(shown))

            Button {
                zoomAroundCenter(axis.magnification * 1.25, axis: axis)
            } label: {
                Label(WStrings.zoomIn, systemImage: "plus.magnifyingglass")
            }
            .help(WStrings.zoomIn)
        }
    }

    /// The buttons keep the middle of the view where it is.
    private func zoomAroundCenter(_ requested: CGFloat, axis: Axis) {
        let center = scrollProbe.offset + axis.viewport / 2
        setZoom(requested, holding: Double(center / axis.width) * axis.duration, at: axis.viewport / 2, axis: axis)
    }

    /// Zooms and scrolls so `time` stays `screenX` from the left of the view.
    private func setZoom(_ requested: CGFloat, holding time: Double, at screenX: CGFloat, axis: Axis) {
        let next = min(axis.range.upperBound, max(axis.range.lowerBound, requested))
        let nextWidth = max(axis.viewport, axis.reference * next)
        zoom = next
        scrollPosition.scrollTo(x: min(max(0, CGFloat(time / axis.duration) * nextWidth - screenX), nextWidth - axis.viewport))
    }

    /// Where a subtitle's block sits on the axis, with room left for the cut between joined subtitles.
    private func blockFrame(_ index: Int, cues: [SubtitleText.Cue], joined: Set<Int>, duration: Double,
                            width: CGFloat) -> (left: CGFloat, width: CGFloat, leading: Bool, trailing: Bool) {
        let start = min(duration, max(0, cues[index].range.lowerBound))
        let end = min(duration, max(start, cues[index].range.upperBound))
        let leading = joined.contains(index - 1)
        let trailing = joined.contains(index)
        let left = CGFloat(start / duration) * width + (leading ? splitGap / 2 : 0)
        let right = CGFloat(end / duration) * width - (trailing ? splitGap / 2 : 0)
        return (left, max(1, right - left), leading, trailing)
    }

    /// A subtitle's block. Each character sits where it is spoken within the subtitle's own range. Black text on
    /// the system gray reads at 3:1 or more against the window and 4.5:1 or more against the text in light and
    /// dark appearances; the label color would not in dark. The subtitle being played is filled with the
    /// highlight color and its text is bold, so it does not rest on color alone.
    private func blockBody(_ index: Int, cues: [SubtitleText.Cue], joined: Set<Int>, waveform: AudioWaveform?,
                           duration: Double, width: CGFloat, playing: Bool) -> some View {
        let frame = blockFrame(index, cues: cues, joined: joined, duration: duration, width: width)
        let characters = Array(cues[index].text)
        let times = characterTimes(cue: cues[index], waveform: waveform, duration: duration)
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: frame.leading ? splitRadius : 0, bottomLeadingRadius: frame.leading ? splitRadius : 0,
            bottomTrailingRadius: frame.trailing ? splitRadius : 0, topTrailingRadius: frame.trailing ? splitRadius : 0,
            style: .continuous)
        return ZStack(alignment: .leading) {
            shape.fill(playing ? Color(nsColor: .selectedContentBackgroundColor) : Color(nsColor: .systemGray))
            HStack(spacing: 0) {
                ForEach(characters.indices, id: \.self) { position in
                    Text(String(characters[position]))
                        .fixedSize()
                        .frame(width: CGFloat((times[position + 1] - times[position]) / duration) * width)
                }
            }
            .fontWeight(playing ? .bold : .regular)
            .foregroundStyle(.black)
            .offset(x: frame.leading ? -splitGap / 2 : 0)
            .accessibilityHidden(true)
        }
        .frame(width: frame.width)
        .frame(maxHeight: .infinity)
        .clipShape(shape)
        .contentShape(shape)
    }

    private func subtitleArea(cues: [SubtitleText.Cue], waveform: AudioWaveform?, duration: Double,
                              width: CGFloat, proxy: ScrollViewProxy) -> some View {
        let joined = Set(boundaries(cues))
        return ZStack(alignment: .topLeading) {
            ForEach(cues.indices, id: \.self) { index in
                let cue = cues[index]
                let start = min(duration, max(0, cue.range.lowerBound))
                let end = min(duration, max(start, cue.range.upperBound))
                let label = WStrings.subtitleTextRange(spokenSeconds(start), spokenSeconds(end))
                Button {
                    activeCue = index
                } label: {
                    blockBody(index, cues: cues, joined: joined, waveform: waveform, duration: duration,
                              width: width, playing: false)
                }
                .buttonStyle(.plain)
                .help(cue.text)
                .accessibilityLabel(label)
                .accessibilityValue(cue.text)
                .accessibilitySortPriority(Double(2 * (cues.count - index)))
                // Return edits the subtitle that has focus; it does not reach the row's add-while-playing.
                .onKeyPress(.return) {
                    activeCue = index
                    return .handled
                }
                .offset(x: blockFrame(index, cues: cues, joined: joined, duration: duration, width: width).left)
                .popover(isPresented: Binding(get: { activeCue == index }, set: { if !$0 { activeCue = nil } })) {
                    SubtitleCueTextEditor(text: cue.text, label: label) { value in
                        guard value != cue.text else { return }
                        apply(actionName: WStrings.changeText) { SubtitleText.replacingText($0, cueIndex: index, with: value) }
                    }
                }
            }
            // The subtitle being played, drawn over its block. It alone reads the playing time, so playing
            // redraws only this.
            SubtitlePlayingBlock(player: player, cues: cues, proxy: proxy, follows: $followsPlaying,
                                 left: { blockFrame($0, cues: cues, joined: joined, duration: duration, width: width).left }) { index in
                blockBody(index, cues: cues, joined: joined, waveform: waveform, duration: duration,
                          width: width, playing: true)
            }
            ForEach(boundaries(cues), id: \.self) { index in
                boundaryHandle(index: index, cues: cues, waveform: waveform, duration: duration, width: width,
                               isAudio: false, sortPriority: Double(2 * (cues.count - index) - 1))
            }
            // The scissors cuts at the character gap it stands over; the rest of a block still opens its text.
            if let gap = scissorsGap, activeCue == nil {
                scissorsButton(help: WStrings.addSubtitleBoundary, color: .black) {
                    splitCue(gap.cue, position: gap.position, at: gap.time, cues: cues, duration: duration)
                    scissorsGap = nil
                }
                .offset(x: CGFloat(gap.time / duration) * width - handleWidth / 2)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onContinuousHover(coordinateSpace: .named(axisSpace)) { phase in
            switch phase {
            case .active(let point):
                // Over the scissors itself the gap stays put, so it can be reached.
                if let gap = scissorsGap,
                   abs(point.x - CGFloat(gap.time / duration) * width) <= handleWidth / 2, point.y <= handleWidth { return }
                scissorsGap = gapNearest(to: Double(point.x / width) * duration, cues: cues, waveform: waveform, duration: duration)
            case .ended:
                scissorsGap = nil
            }
        }
        .accessibilityElement(children: .contain)
        .focusable()
        .focused($focus, equals: .subtitle)
        .accessibilityLabel(WStrings.subtitleTextRow)
        .accessibilityAction(named: WStrings.addSubtitleBoundary) {
            addWhilePlaying(cues: cues, waveform: waveform, duration: duration, isAudio: false)
        }
        .onKeyPress(.return, phases: [.down, .repeat]) { press in
            guard press.modifiers.isDisjoint(with: [.command, .option, .control, .shift]), player.isPlaying else { return .ignored }
            addWhilePlaying(cues: cues, waveform: waveform, duration: duration, isAudio: false)
            return .handled
        }
    }

    private func waveformArea(cues: [SubtitleText.Cue], waveform: AudioWaveform?,
                              duration: Double, width: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            // Only the tiles on screen are made, so zooming in does not draw the whole axis.
            LazyHStack(spacing: 0) {
                ForEach(0..<Int(ceil(width / tileWidth)), id: \.self) { tile in
                    let left = CGFloat(tile) * tileWidth
                    Canvas { context, size in
                        guard let waveform else { return }
                        var path = Path()
                        let count = max(1, Int(size.width / 2))
                        for i in 0..<count {
                            let start = duration * Double(left + CGFloat(i) / CGFloat(count) * size.width) / Double(width)
                            let end = duration * Double(left + CGFloat(i + 1) / CGFloat(count) * size.width) / Double(width)
                            let height = CGFloat(waveform.peak(from: start, to: end)) * size.height * 0.45
                            let x = CGFloat(i) / CGFloat(count) * size.width
                            path.move(to: CGPoint(x: x, y: size.height / 2 - height))
                            path.addLine(to: CGPoint(x: x, y: size.height / 2 + height))
                        }
                        context.stroke(path, with: .foreground, lineWidth: 1)
                    }
                    .frame(width: min(tileWidth, width - left))
                }
            }
            .frame(width: width, height: waveformHeight)
            .contentShape(Rectangle())
            .gesture(SpatialTapGesture().onEnded { event in
                addBoundary(at: Double(event.location.x / width) * duration,
                            cues: cues, waveform: waveform, duration: duration, isAudio: true)
            })
            ForEach(boundaries(cues), id: \.self) { index in
                boundaryHandle(index: index, cues: cues, waveform: waveform, duration: duration, width: width,
                               isAudio: true, sortPriority: Double(cues.count - index))
            }
            // Where a click would cut: a thin line and the scissors at the pointer.
            if let x = audioHoverX {
                Rectangle().fill(.secondary).frame(width: 1).frame(maxHeight: .infinity)
                    .offset(x: x - 0.5)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                scissorsButton(help: WStrings.addAudioBoundary, color: .primary) {
                    addBoundary(at: Double(x / width) * duration, cues: cues, waveform: waveform,
                                duration: duration, isAudio: true)
                    audioHoverX = nil
                }
                .offset(x: x - handleWidth / 2)
            }
        }
        .frame(height: waveformHeight)
        .onContinuousHover(coordinateSpace: .named(axisSpace)) { phase in
            switch phase {
            case .active(let point): audioHoverX = point.x
            case .ended: audioHoverX = nil
            }
        }
        .accessibilityElement(children: .contain)
        .focusable()
        .accessibilityLabel(WStrings.audioRow)
        .accessibilityAction(named: WStrings.addAudioBoundary) {
            addWhilePlaying(cues: cues, waveform: waveform, duration: duration, isAudio: true)
        }
        .onKeyPress(.return, phases: [.down, .repeat]) { press in
            guard press.modifiers.isDisjoint(with: [.command, .option, .control, .shift]), player.isPlaying else { return .ignored }
            addWhilePlaying(cues: cues, waveform: waveform, duration: duration, isAudio: true)
            return .handled
        }
    }

    private func boundaries(_ cues: [SubtitleText.Cue]) -> [Int] {
        guard cues.count > 1 else { return [] }
        return (0..<(cues.count - 1)).filter { cues[$0].range.upperBound == cues[$0 + 1].range.lowerBound }
    }

    /// The scissors: a symbol button at the top of a row. Cutting by pointer has the keyboard and
    /// VoiceOver actions as its alternative, so the scissors itself is left out of both.
    private func scissorsButton(help: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "scissors")
                .foregroundStyle(color)
                .frame(width: handleWidth, height: handleWidth)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .focusable(false)
        .accessibilityHidden(true)
    }

    /// The character gap, within the subtitle at `time`, whose place on the axis is nearest to `time`.
    private func gapNearest(to time: Double, cues: [SubtitleText.Cue], waveform: AudioWaveform?,
                            duration: Double) -> (cue: Int, position: Int, time: Double)? {
        guard let index = cues.firstIndex(where: { $0.range.contains(time) }), cues[index].text.count > 1 else { return nil }
        let times = characterTimes(cue: cues[index], waveform: waveform, duration: duration)
        let position = (1..<cues[index].text.count).min { abs(times[$0] - time) < abs(times[$1] - time) }
        return position.map { (index, $0, times[$0]) }
    }

    /// The boundary after cue `index`: a line in the audio row, the gap between two blocks in the subtitle row.
    private func boundaryHandle(index: Int, cues: [SubtitleText.Cue], waveform: AudioWaveform?,
                                duration: Double, width: CGFloat, isAudio: Bool, sortPriority: Double) -> some View {
        let time = cues[index].range.upperBound
        let shownTime = isAudio ? time : textDrag.flatMap { $0.index == index ? $0.time : nil } ?? time
        let selected = selectedBoundaryTime == time
        let highlight = Color(nsColor: .selectedContentBackgroundColor)
        // Boundaries closer than the handle's width share the space between them instead of overlapping.
        let nearest = boundaries(cues).filter { $0 != index }
            .map { CGFloat(abs(cues[$0].range.upperBound - time) / duration) * width }.min() ?? handleWidth
        let hitWidth = max(1, min(handleWidth, nearest))
        return Button { selectedBoundaryTime = time } label: {
            ZStack {
                if isAudio {
                    // A selected line is also wider, so selection does not rest on color alone.
                    Rectangle().fill(selected ? highlight : Color.primary).frame(width: selected ? 4 : 2)
                } else if selected {
                    RoundedRectangle(cornerRadius: 1).fill(highlight).frame(width: 2, height: 24)
                }
            }
            .frame(width: hitWidth)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .offset(x: CGFloat(shownTime / duration) * width - hitWidth / 2)
        // The pointer is measured on the axis, which does not move with the handle, so the handle keeps up with it.
        .simultaneousGesture(DragGesture(minimumDistance: 2, coordinateSpace: .named(axisSpace))
            .onChanged { value in
                if dragging == nil {
                    dragging = index
                    draggingAudio = isAudio
                    dragStart = time
                    selectedBoundaryTime = time
                    if isAudio { model.beginEditGesture() }
                }
                let next = SubtitleText.rounded(min(duration, max(0, (dragStart ?? time) + Double((value.location.x - value.startLocation.x) / width) * duration)))
                if isAudio {
                    if apply(actionName: WStrings.moveSubtitleBoundary, { SubtitleText.movingTimeBoundary($0, afterCueAt: index, toSourceSeconds: next) }) {
                        selectedBoundaryTime = next
                    }
                } else {
                    textDrag = (index, next)
                }
            }
            .onEnded { _ in
                if isAudio {
                    model.endEditGesture(actionName: WStrings.moveSubtitleBoundary)
                } else if let drop = textDrag {
                    moveTextBoundary(index: index, to: drop.time, cues: cues, waveform: waveform, duration: duration)
                }
                dragging = nil
                draggingAudio = false
                dragStart = nil
                textDrag = nil
            })
        .accessibilityLabel(isAudio ? WStrings.audioBoundary : WStrings.subtitleBoundary)
        // The neighbouring subtitles come before and after in reading order; the audio boundary's own value is its time.
        .accessibilityValue(isAudio
            ? spokenSeconds(time)
            : ListFormatter.localizedString(byJoining: [cues[index].text, cues[index + 1].text]))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilitySortPriority(sortPriority)
        .accessibilityAdjustableAction { direction in
            shiftBoundary(index: index, steps: direction == .increment ? 1 : -1, cues: cues, isAudio: isAudio)
        }
        .onKeyPress(keys: [.leftArrow, .rightArrow], phases: [.down, .repeat]) { press in
            guard let step = arrowStep(press) else { return .ignored }
            shiftBoundary(index: index, steps: step, cues: cues, isAudio: isAudio)
            return .handled
        }
        .onKeyPress(.return) {
            selectedBoundaryTime = time
            return .handled
        }
        .accessibilityAction(named: isAudio ? WStrings.removeAudioBoundary : WStrings.removeSubtitleBoundary) {
            removeBoundary(afterCueAt: index, at: time)
        }
        .accessibilityActions {
            ForEach(boundaryMoves(index: index, cues: cues, isAudio: isAudio), id: \.steps) { move in
                Button(move.name) { shiftBoundary(index: index, steps: move.steps, cues: cues, isAudio: isAudio) }
            }
        }
    }

    /// The moves of one step earlier and later, named for what they do: an audio boundary moves one frame,
    /// a text boundary one character. A move that cannot be made is not offered.
    private func boundaryMoves(index: Int, cues: [SubtitleText.Cue], isAudio: Bool) -> [(steps: Int, name: String)] {
        let frames = max(1, model.project.settings.frameRate)
        return [-1, 1].compactMap { steps in
            if isAudio {
                let time = cues[index].range.upperBound + Double(steps) / frames
                guard time > cues[index].range.lowerBound, time < cues[index + 1].range.upperBound else { return nil }
                let seconds = (1 / frames).formatted(.number.precision(.fractionLength(0...3)))
                return (steps, steps < 0 ? WStrings.moveAudioBoundaryEarlier(seconds) : WStrings.moveAudioBoundaryLater(seconds))
            }
            let combined = cues[index].text + cues[index + 1].text
            let position = cues[index].text.count + steps
            guard position > 0, position < combined.count else { return nil }
            return (steps, WStrings.moveSubtitleTextBoundaryBetween(String(combined.prefix(position)),
                                                                    String(combined.dropFirst(position))))
        }
    }

    private func removeBoundary(afterCueAt index: Int, at time: Double) {
        if apply(actionName: WStrings.removeSubtitleBoundary, { SubtitleText.removingBoundary($0, afterCueAt: index) }),
           selectedBoundaryTime == time {
            selectedBoundaryTime = nil
        }
    }

    /// Puts the text boundary at the character gap nearest to where the pointer let go, among the gaps
    /// as they are drawn: the characters of each subtitle sit within that subtitle's own range.
    private func moveTextBoundary(index: Int, to time: Double, cues: [SubtitleText.Cue],
                                  waveform: AudioWaveform?, duration: Double) {
        let combined = cues[index].text + cues[index + 1].text
        let firstCount = cues[index].text.count
        let firstTimes = characterTimes(cue: cues[index], waveform: waveform, duration: duration)
        let secondTimes = characterTimes(cue: cues[index + 1], waveform: waveform, duration: duration)
        func gapTime(_ position: Int) -> Double {
            position <= firstCount ? firstTimes[position] : secondTimes[position - firstCount]
        }
        guard combined.count > 1,
              let position = (1..<combined.count).min(by: { abs(gapTime($0) - time) < abs(gapTime($1) - time) }),
              position != firstCount else { return }
        let offset = combined.index(combined.startIndex, offsetBy: position).utf16Offset(in: combined)
        apply(actionName: WStrings.moveSubtitleBoundary) { SubtitleText.movingTextBoundary($0, afterCueAt: index, utf16Offset: offset) }
    }

    /// An arrow key moves one frame; with Option it moves `coarseStep` frames. Other modifiers are for other commands.
    private func arrowStep(_ press: KeyPress) -> Int? {
        guard press.modifiers.isDisjoint(with: [.command, .control, .shift]) else { return nil }
        return (press.key == .rightArrow ? 1 : -1) * (press.modifiers.contains(.option) ? coarseStep : 1)
    }

    /// Audio boundaries move by frames; a text boundary moves one character whatever the step.
    private func shiftBoundary(index: Int, steps: Int, cues: [SubtitleText.Cue], isAudio: Bool) {
        if isAudio {
            let time = SubtitleText.rounded(cues[index].range.upperBound + Double(steps) / max(1, model.project.settings.frameRate))
            if apply(actionName: WStrings.moveSubtitleBoundary, { SubtitleText.movingTimeBoundary($0, afterCueAt: index, toSourceSeconds: time) }) {
                selectedBoundaryTime = time
            }
        } else {
            let combined = cues[index].text + cues[index + 1].text
            let position = cues[index].text.count + steps.signum()
            guard position > 0, position < combined.count else { return }
            let offset = combined.index(combined.startIndex, offsetBy: position).utf16Offset(in: combined)
            apply(actionName: WStrings.moveSubtitleBoundary) { SubtitleText.movingTextBoundary($0, afterCueAt: index, utf16Offset: offset) }
        }
    }

    /// Cuts where the source is playing now. Nothing is cut when it is not playing.
    private func addWhilePlaying(cues: [SubtitleText.Cue], waveform: AudioWaveform?, duration: Double, isAudio: Bool) {
        guard player.isPlaying else { return }
        addBoundary(at: player.time, cues: cues, waveform: waveform, duration: duration, isAudio: isAudio)
    }

    private func addBoundary(at time: Double, cues: [SubtitleText.Cue], waveform: AudioWaveform?,
                             duration: Double, isAudio: Bool) {
        var candidates: [(cue: Int, position: Int, time: Double)] = []
        for index in cues.indices where cues[index].text.count > 1 {
            let times = characterTimes(cue: cues[index], waveform: waveform, duration: duration)
            for position in 1..<cues[index].text.count {
                candidates.append((index, position, times[position]))
            }
        }
        if isAudio { candidates.removeAll { !cues[$0.cue].range.contains(time) } }
        guard let candidate = candidates.min(by: { abs($0.time - time) < abs($1.time - time) }) else { return }
        splitCue(candidate.cue, position: candidate.position, at: isAudio ? time : candidate.time, cues: cues, duration: duration)
    }

    /// Cuts subtitle `index` after `position` characters, at `time` on the axis.
    private func splitCue(_ index: Int, position: Int, at time: Double, cues: [SubtitleText.Cue], duration: Double) {
        let cue = cues[index]
        let offset = cue.text.index(cue.text.startIndex, offsetBy: position).utf16Offset(in: cue.text)
        let lower = max(0, cue.range.lowerBound)
        let upper = min(duration, cue.range.upperBound)
        guard lower < upper else { return }
        let sourceTime = min(upper.nextDown, max(lower.nextUp, time))
        apply(actionName: WStrings.addSubtitleBoundary) { SubtitleText.splitting($0, cueIndex: index, atSourceSeconds: sourceTime, utf16Offset: offset) }
    }

    @discardableResult
    private func apply(actionName: String, _ operation: (String) -> String?) -> Bool {
        let target = WalavideoAPI.subtitle(in: objectID)
        guard let current = target.value(in: model.project), let result = operation(current) else { return false }
        model.edit([target], actionName: actionName) { $0 = result }
        return true
    }

    /// Used only to place a boundary in the text. Explicit cue boundaries remain authoritative.
    private func characterTimes(cue: SubtitleText.Cue, waveform: AudioWaveform?, duration: Double) -> [Double] {
        let count = cue.text.count
        let start = min(duration, max(0, cue.range.lowerBound))
        guard count > 0 else { return [start] }
        let end = min(duration, max(start, cue.range.upperBound))
        guard let waveform, waveform.binDuration > 0 else {
            return (0...count).map { start + (end - start) * Double($0) / Double(count) }
        }
        let first = min(waveform.peaks.count, max(0, Int(start / waveform.binDuration)))
        let last = min(waveform.peaks.count, max(first, Int(ceil(end / waveform.binDuration))))
        let weights = waveform.peaks[first..<last].map { Double(max(0, $0)) }
        let total = weights.reduce(0, +)
        var times = [start]
        var cursor = 0
        var accumulated = 0.0
        for index in 1..<count {
            if total == 0 {
                times.append(start + (end - start) * Double(index) / Double(count))
            } else {
                let wanted = total * Double(index) / Double(count)
                while cursor < weights.count && accumulated + weights[cursor] < wanted {
                    accumulated += weights[cursor]
                    cursor += 1
                }
                let fraction = cursor < weights.count && weights[cursor] > 0
                    ? (wanted - accumulated) / weights[cursor] : 0
                times.append(min(end, max(start, (Double(first + cursor) + fraction) * waveform.binDuration)))
            }
        }
        times.append(end)
        return times
    }
}

/// Seconds as spoken and shown to assistive technologies: at most millisecond precision, in the person's locale.
private func spokenSeconds(_ seconds: Double) -> String {
    Measurement(value: seconds, unit: UnitDuration.seconds)
        .formatted(.measurement(width: .abbreviated, usage: .general,
                                numberFormatStyle: .number.precision(.fractionLength(0...3))))
}

/// The horizontal scroll offset, read when zooming. A class so that writing it redraws nothing.
@MainActor
private final class SubtitleScrollProbe {
    var offset: CGFloat = 0
}

/// Plays the selected object's source on its own time, apart from the space's timeline.
@MainActor
@Observable
private final class SubtitleSourcePlayer {
    private(set) var isPlaying = false
    /// Seconds into the source while playing.
    private(set) var time = 0.0
    @ObservationIgnored private var player: AVPlayer?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?

    /// Plays from the start of the source.
    func play(_ url: URL) {
        stop()
        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] time in
            MainActor.assumeIsolated { if time.seconds.isFinite { self?.time = time.seconds } }
        }
        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,
                                                             object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
        self.player = player
        time = 0
        isPlaying = true
        player.play()
    }

    func stop() {
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        timeObserver = nil
        endObserver = nil
        player?.pause()
        player = nil
        isPlaying = false
    }
}

/// The subtitle being played, drawn in place. It reads the playing time apart from the panel, and scrolls to
/// itself as playing moves on while `follows` holds.
private struct SubtitlePlayingBlock<Block: View>: View {
    let player: SubtitleSourcePlayer
    let cues: [SubtitleText.Cue]
    let proxy: ScrollViewProxy
    @Binding var follows: Bool
    let left: (Int) -> CGFloat
    @ViewBuilder let block: (Int) -> Block

    var body: some View {
        let index = player.isPlaying ? cues.firstIndex { $0.range.contains(player.time) } : nil
        Group {
            if let index {
                HStack(spacing: 0) {
                    Color.clear.frame(width: left(index))
                    block(index).id("playing")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .onChange(of: index) {
            if index != nil && follows { proxy.scrollTo("playing") }
        }
        .onChange(of: player.isPlaying) {
            if player.isPlaying { follows = true }
        }
    }
}

/// A subtitle's text in the same native field as the inspector's text. The text is kept as a draft and
/// saved when the popover closes, however it closes.
private struct SubtitleCueTextEditor: View {
    let label: String
    let commit: (String) -> Void
    @State private var draft: String
    @State private var selection: TextUTF16Range

    init(text: String, label: String, commit: @escaping (String) -> Void) {
        self.label = label
        self.commit = commit
        _draft = State(initialValue: text)
        _selection = State(initialValue: TextUTF16Range(location: (text as NSString).length, length: 0))
    }

    var body: some View {
        // Unconfirmed (marked) text is part of the draft, so closing during input does not lose it.
        TextInspectorNativeField(text: draft, selection: $selection,
                                 onTextChange: { value, _ in draft = value },
                                 onEditingBegan: {}, onEditingEnded: {}, focusesOnAppear: true)
            .frame(width: 260)
            .accessibilityLabel(label)
            .padding()
            .onDisappear { commit(draft) }
    }
}
