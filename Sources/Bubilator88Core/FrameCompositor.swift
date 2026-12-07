// FrameCompositor.swift — turns the machine's video state into one RGBA frame.
//
// Resolves the palettes from the bus, picks the graphics renderer for the
// current mode, and lays the text layer over it. This used to be written out
// twice, in the macOS app (EmulatorViewModel+Rendering.swift) and in CApi for
// the Windows shell, and BootTester had a third that differed; the app and
// CApi now call `PC88.render`, which lands here, and BootTester calls it too.

/// Composites the graphics and text layers of a `Machine` into a 640×400
/// RGBA buffer. Stateless apart from the `ScreenRenderer` it reuses.
package final class FrameCompositor {

  private let renderer = ScreenRenderer()

  package init() {}

  /// - Parameters:
  ///   - blinkCursor: honour the CRTC's cursor blink phase. Pass false while
  ///     the machine is paused, so a frozen frame does not keep blinking.
  ///   - textLayerEnabled: debug switch that hides the text layer.
  ///   - markTextPixels: tag text-layer pixels with
  ///     `ScreenRenderer.textPixelAlphaTag` in the alpha channel, so a display
  ///     shader can exempt them from scanline dimming.
  package func render(
    _ machine: Machine,
    into pixelBuffer: inout [UInt8],
    blinkCursor: Bool,
    textLayerEnabled: Bool = true,
    markTextPixels: Bool = false
  ) {
    let bus = machine.bus
    let crtc = machine.crtc
    let frame = Frame(
      textData: bus.readTextVRAM(),
      attrData: bus.readTextAttributes(),
      crtcLines: Int(crtc.linesPerScreen),
      // Line-skip mode keeps the older cell height; nothing measured says how
      // it combines with the CRTC's row pitch.
      rowHeight400: crtc.skipLine || crtc.textRowHeight400 <= 0
        ? nil : crtc.textRowHeight400,
      // BubiC pc88.cpp:4179-4181 — cursor toggles twice per blinkRate
      // window (≈ rate/2 cadence), so the visible cursor blinks roughly
      // 2× faster than the attribute BLINK rate.
      cursorVisible: blinkCursor
        ? crtc.cursorEnabled && !crtc.blinkCursorOff
        : crtc.cursorEnabled
    )

    // Registers changed during the display draw the frame in bands, each with
    // the values it was shown with (vraminfo: palette per scan line, 200/400
    // lines and graphics on/off from partway down).
    if let bands = bus.rasterFrameCompleted?.bands() {
      for band in bands {
        renderBand(machine, frame: frame, state: band.state, rows: band.rows,
                   into: &pixelBuffer, textLayerEnabled: textLayerEnabled,
                   markTextPixels: markTextPixels)
      }
    } else {
      renderBand(machine, frame: frame, state: bus.rasterVideoState, rows: 0..<400,
                 into: &pixelBuffer, textLayerEnabled: textLayerEnabled,
                 markTextPixels: markTextPixels)
    }
  }

  /// What every band of a frame shares.
  private struct Frame {
    let textData: [UInt8]
    let attrData: [UInt8]
    let crtcLines: Int
    let rowHeight400: Int?
    let cursorVisible: Bool
  }

  /// Draw output rows `rows` with the mid-frame registers in `state`.
  private func renderBand(
    _ machine: Machine,
    frame: Frame,
    state: RasterVideoState,
    rows: Range<Int>,
    into pixelBuffer: inout [UInt8],
    textLayerEnabled: Bool,
    markTextPixels: Bool
  ) {
    let bus = machine.bus
    let crtc = machine.crtc
    let graphicsPalette = Self.effectiveRenderPalette(
      busPalette: state.palette,
      graphicsColorMode: state.graphicsColorMode,
      graphicsDisplayEnabled: state.graphicsDisplayEnabled,
      analogPalette: bus.analogPalette,
      borderColor: state.borderColor,
      analogBackground: state.analogBackground
    )
    let textPalette = Self.effectiveTextPalette(
      busPalette: state.palette,
      graphicsColorMode: state.graphicsColorMode,
      analogPalette: bus.analogPalette,
      borderColor: state.borderColor,
      analogBackground: state.analogBackground
    )
    let planes = bus.renderGVRAMPlanes(
      graphicsDisplayEnabled: state.graphicsDisplayEnabled,
      graphicsColorMode: state.graphicsColorMode)
    let attributeGraphAttrData = Self.attributeGraphAttributes(
      from: frame.attrData,
      textDisplayMode: bus.textDisplayMode,
      textRows: frame.crtcLines,
      reverseDisplay: crtc.reverseDisplay,
      crtcStopped: !crtc.displayEnabled,
      monoText: !bus.colorMode,
      blockCursor: frame.cursorVisible && (crtc.cursorMode & 0x02) != 0
        ? (x: crtc.cursorX, y: crtc.cursorY) : nil
    )
    // B/W graphics: palette[0] above is the background; lit dots take the
    // attribute color, so color 0 gets its own entry.
    var attributeGraphPalette = graphicsPalette
    attributeGraphPalette[0] = Self.attributeGraphColorZero(
      busPalette: state.palette,
      analogPalette: bus.analogPalette
    )

    if state.graphicsColorMode {
      renderer.renderDoubled(
        blueVRAM: planes.blue,
        redVRAM: planes.red,
        greenVRAM: planes.green,
        palette: graphicsPalette,
        rows: rows,
        into: &pixelBuffer
      )
    } else if state.is400LineMode {
      renderer.renderAttributeGraph400(
        blueVRAM: planes.blue,
        redVRAM: planes.red,
        attrData: attributeGraphAttrData,
        palette: attributeGraphPalette,
        columns80: bus.columns80,
        textRows: frame.crtcLines,
        graphicsDisplayEnabled: state.graphicsDisplayEnabled,
        background: graphicsPalette[0],
        rowHeight400: frame.rowHeight400,
        rows: rows,
        into: &pixelBuffer
      )
    } else {
      renderer.renderAttributeGraph200(
        blueVRAM: planes.blue,
        redVRAM: planes.red,
        greenVRAM: planes.green,
        attrData: attributeGraphAttrData,
        palette: attributeGraphPalette,
        columns80: bus.columns80,
        textRows: frame.crtcLines,
        graphicsDisplayEnabled: state.graphicsDisplayEnabled,
        background: graphicsPalette[0],
        rowHeight400: frame.rowHeight400,
        rows: rows,
        into: &pixelBuffer
      )
    }

    renderer.renderTextOverlay(
      textData: frame.textData,
      attrData: frame.attrData,
      fontROM: machine.fontROM,
      palette: textPalette,
      displayEnabled: Self.effectiveTextDisplayEnabled(
        busTextDisplayEnabled: bus.textDisplayEnabled,
        debugTextLayerEnabled: textLayerEnabled
      ),
      columns80: bus.columns80,
      colorMode: bus.colorMode,
      attributeGraphMode: state.graphicsDisplayEnabled && !state.graphicsColorMode,
      textRows: frame.crtcLines,
      cursorX: crtc.cursorX,
      cursorY: crtc.cursorY,
      cursorVisible: frame.cursorVisible,
      cursorBlock: (crtc.cursorMode & 0x02) != 0,
      // Always true: the pixel buffer is 640×400 regardless of display mode
      // (200-line output is line-doubled into it), so text is drawn at the
      // 400-line cell height to match. Nothing to do with the monitor type.
      is400Line: true,
      skipLine: crtc.skipLine,
      rowHeight400: frame.rowHeight400,
      linesPerRaster: crtc.textLinesPerRaster400,
      rows: rows,
      markTextPixels: markTextPixels,
      into: &pixelBuffer
    )
  }

  // MARK: - Palette helpers

  /// Attributes that color B/W graphics while text is off: white, except
  /// with the CRTC stopped.
  ///
  /// vraminfo: 「白黒モード時に CRTC にリセットコマンドを送って止めると、「白」の
  /// 部分はカラーコード 0 番の色になる」. M88M does this by clearing the text
  /// color and reverse bits when the CRTC stops (`CRTC::ClearText`), and ORs
  /// in 7 when port 0x30 bit 1 selects mono text — so The Man I Love, which
  /// stops the CRTC with mono text, keeps its B/W title white.
  ///
  /// `blockCursor` is the visible block cursor's cell. The CRTC applies the
  /// cursor as a reverse attribute, and B/W graphics take their reverse from
  /// the attributes, so the cursor inverts the graphics cell too (BubiC XORs
  /// it into the shared `attrib.expand`). N88-日本語BASIC draws its text into
  /// graphics over blank text VRAM, so this is the only place its cursor shows.
  package static func attributeGraphAttributes(
    from attrData: [UInt8],
    textDisplayMode: Pc88Bus.TextDisplayMode,
    textRows: Int,
    reverseDisplay: Bool,
    crtcStopped: Bool = false,
    monoText: Bool = false,
    blockCursor: (x: Int, y: Int)? = nil
  ) -> [UInt8] {
    guard textDisplayMode == .disabled else {
      guard let blockCursor,
            (0..<ScreenRenderer.textCols80).contains(blockCursor.x),
            (0..<textRows).contains(blockCursor.y)
      else { return attrData }
      let index = blockCursor.y * ScreenRenderer.textCols80 + blockCursor.x
      guard index < attrData.count else { return attrData }
      var attrs = attrData
      attrs[index] ^= 0x01
      return attrs
    }
    let defaultAttr: UInt8 = crtcStopped
      ? (monoText ? 0xE0 : 0x00)
      : 0xE0 | (reverseDisplay ? 0x01 : 0x00)
    return Array(
      repeating: defaultAttr,
      count: max(textRows, 1) * ScreenRenderer.textCols80
    )
  }

  package static func effectiveTextDisplayEnabled(
    busTextDisplayEnabled: Bool,
    debugTextLayerEnabled: Bool
  ) -> Bool {
    busTextDisplayEnabled && debugTextLayerEnabled
  }

  package static func port52BackgroundColor(_ value: UInt8) -> (r: UInt8, g: UInt8, b: UInt8) {
    (
      r: (value & 0x20) != 0 ? 0xFF : 0x00,
      g: (value & 0x40) != 0 ? 0xFF : 0x00,
      b: (value & 0x10) != 0 ? 0xFF : 0x00
    )
  }

  /// What the "black" of B/W graphics is painted with.
  ///
  /// vraminfo, port 0x52: 「グラフィックの白黒モード（200/400ライン共)時に
  /// 「黒」の部分を任意の 8 色に変えることが出来ます。… $32 の bit5=0
  /// デジタルモードである必要があります。アナログで背景色を設定するには
  /// ポート $54 を使いましょう」— so the digital three bits of port 0x52 in
  /// digital mode, and the separate analog background register (port 0x54
  /// with bit 7 set, 512 colours) in analog mode. M88M keeps one `bgpal` and
  /// lets each port write it in its own mode (`Screen::Out52` / `Out54`).
  package static func backgroundColor(
    borderColor: UInt8,
    analogPalette: Bool,
    analogBackground: (b: UInt8, r: UInt8, g: UInt8)
  ) -> (r: UInt8, g: UInt8, b: UInt8) {
    guard analogPalette else { return Self.port52BackgroundColor(borderColor) }
    return ScreenRenderer.expandPalette([analogBackground])[0]
  }

  package static func effectiveRenderPalette(
    busPalette: [(b: UInt8, r: UInt8, g: UInt8)],
    graphicsColorMode: Bool,
    graphicsDisplayEnabled: Bool,
    analogPalette: Bool,
    borderColor: UInt8,
    analogBackground: (b: UInt8, r: UInt8, g: UInt8)
  ) -> [(r: UInt8, g: UInt8, b: UInt8)] {
    let programmablePalette = ScreenRenderer.expandPalette(busPalette)
    let backgroundColor = Self.backgroundColor(
      borderColor: borderColor, analogPalette: analogPalette,
      analogBackground: analogBackground)
    var palette = (graphicsColorMode || analogPalette)
      ? programmablePalette
      : ScreenRenderer.defaultPalette
    if !graphicsColorMode {
      palette[0] = backgroundColor
    }
    // BubiC forces palette index 0 to black while color graphics output is disabled.
    // Without this, transient graphics-off frames inherit the programmable palette[0]
    // and can flash as a full-screen color instead of black.
    if graphicsColorMode && !graphicsDisplayEnabled {
      palette[0] = ScreenRenderer.defaultPalette[0]
    }
    return palette
  }

  /// The color of B/W graphics' lit dots under attribute color 0: the fixed
  /// digital black, or analog palette 0 — not the port 0x52 background
  /// (vraminfo: 白黒グラフィックの「白」はテキストアトリビュートの色。M88M
  /// `Screen::UpdatePalette` likewise takes it from the text palette).
  package static func attributeGraphColorZero(
    busPalette: [(b: UInt8, r: UInt8, g: UInt8)],
    analogPalette: Bool
  ) -> (r: UInt8, g: UInt8, b: UInt8) {
    analogPalette
      ? ScreenRenderer.expandPalette(busPalette)[0]
      : ScreenRenderer.defaultPalette[0]
  }

  package static func effectiveTextPalette(
    busPalette: [(b: UInt8, r: UInt8, g: UInt8)],
    graphicsColorMode: Bool,
    analogPalette: Bool,
    borderColor: UInt8,
    analogBackground: (b: UInt8, r: UInt8, g: UInt8)
  ) -> [(r: UInt8, g: UInt8, b: UInt8)] {
    let programmablePalette = ScreenRenderer.expandPalette(busPalette)
    let backgroundColor = Self.backgroundColor(
      borderColor: borderColor, analogPalette: analogPalette,
      analogBackground: analogBackground)
    // BubiC keeps text colors on the fixed digital palette except in analog
    // attribute-graphics mode. Entry 0 is still special: hi-color tracks the
    // programmable palette 0, while non-hi-color uses the background register.
    var palette = analogPalette && !graphicsColorMode
      ? programmablePalette
      : ScreenRenderer.defaultPalette
    if graphicsColorMode {
      palette[0] = programmablePalette[0]
    } else {
      palette[0] = backgroundColor
    }
    return palette
  }
}
