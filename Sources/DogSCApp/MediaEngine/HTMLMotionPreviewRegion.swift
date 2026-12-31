import CoreImage
import Foundation

/// A single, materialized preview raster. Two web workers can seek
/// independently without retaining a chain of prior frame composites.
struct HTMLMotionReference: Sendable {
    let layout: HTMLMotionLayout
    let image: CIImage
    let opaque: Bool
    // A CIImage backed by an IOSurface may not expose its pixelBuffer.
    // Retain the original immutable upload for an occasional reference update.
    var upload: MotionPreviewSurfaces.Upload? = nil
}

/// Describes paint after a seek in CSS coordinates, in DOM order. Unknown
/// paint isn't represented here and always goes through full WebKit capture.
struct HTMLMotionLayout: Sendable {
    private struct Item: Sendable {
        let key: String
        let bounds: CGRect
    }

    let hasVectors: Bool
    private let modified: Date
    private let background: String
    private let items: [Item]

    init?(_ value: Any?, modified: Date) {
        self.modified = modified
        guard let fields = value as? [String: Any], let background = fields["background"] as? String,
              let rows = fields["items"] as? [[Any]], rows.count <= 144 else { return nil }
        hasVectors = fields["vectors"] as? Bool == true
        var items: [Item] = []
        for row in rows {
            guard row.count == 5, let key = row[0] as? String,
                  let x = row[1] as? Double, let y = row[2] as? Double,
                  let w = row[3] as? Double, let h = row[4] as? Double,
                  x.isFinite, y.isFinite, w.isFinite, h.isFinite, w >= 0, h >= 0 else { return nil }
            let bounds = key.isEmpty ? CGRect.null : CGRect(x: x, y: y, width: w, height: h)
            items.append(Item(key: key, bounds: bounds))
        }
        self.background = background
        self.items = items
    }

    /// Include both the vacated pixels and new ink, including deleted or
    /// reordered elements. An empty rectangle means exact reference reuse.
    func changes(from old: Self, viewport: CGSize) -> CGRect? {
        guard modified == old.modified, background == old.background else { return nil }
        var dirty = CGRect.null
        for i in 0..<max(items.count, old.items.count) {
            if i < items.count, i < old.items.count, items[i].key == old.items[i].key { continue }
            if i < items.count { dirty = dirty.union(items[i].bounds) }
            if i < old.items.count { dirty = dirty.union(old.items[i].bounds) }
        }
        // WebKit clips SVG paths at slightly different subpixels if the
        // horizontal origin shifts. Preserve the page's left edge.
        if (hasVectors || old.hasVectors), !dirty.isNull {
            dirty = dirty.union(CGRect(x: 0, y: dirty.minY, width: 1, height: dirty.height))
        }
        return dirty.intersection(CGRect(origin: .zero, size: viewport))
    }

    // Align edges to both grids, so fractional 5K scales keep exactly the
    // original glyph sampling and gradient origin. Round out, never inward.
    static func alignedRegion(_ rect: CGRect, viewport: CGSize, output: CGSize) -> CGRect? {
        var a = Int(viewport.height), b = Int(output.height)
        while b != 0 { (a, b) = (b, a % b) }
        let step = viewport.height / CGFloat(a)
        let x = max(0, floor(rect.minX / step) * step)
        let y = max(0, floor(rect.minY / step) * step)
        let right = min(viewport.width, ceil(rect.maxX / step) * step)
        let bottom = min(viewport.height, ceil(rect.maxY / step) * step)
        guard x < right, y < bottom, (right - x) * (bottom - y) <= viewport.width * viewport.height * 0.65 else { return nil }
        return CGRect(x: x, y: y, width: right - x, height: bottom - y)
    }

    // A transparent text band needs no retained pixels. For a painted
    // backdrop or widely separated elements, compare each box to the
    // reference. No DOM mutation, asynchronous observer or extra WebKit IPC.
    static let measurePreviewPaint = """
    const root = document.documentElement;
    let lo = Infinity, hi = -Infinity, nodes = 0, transparent = true, length = 0;
    const boxes = [];
    // A clipped SVG made of primitives paints only inside its viewport.
    // Include inherited paint as well as geometry. Never infer bounds for
    // external images, filters, use references, text or nested animations.
    function vectorPaint(el, style) {
        if (style.overflowX !== 'hidden' || style.overflowY !== 'hidden') return null;
        const parts = [];
        for (const shape of el.children) {
            if (++nodes > 144 || shape.childElementCount ||
                !['path','circle','rect','line','polygon','polyline','ellipse'].includes(shape.localName)) return null;
            const p = getComputedStyle(shape);
            if (p.filter !== 'none' || p.maskImage !== 'none' || p.clipPath !== 'none' ||
                p.markerStart !== 'none' || p.markerMid !== 'none' || p.markerEnd !== 'none' ||
                p.fill.includes('url(') || p.stroke.includes('url(')) return null;
            parts.push([p.display,p.visibility,p.transform,p.transformOrigin,p.opacity,p.fill,p.fillOpacity,
                p.fillRule,p.stroke,p.strokeWidth,p.strokeOpacity,p.strokeDasharray,p.strokeDashoffset,
                p.strokeLinecap,p.strokeLinejoin,p.strokeMiterlimit,p.paintOrder,p.vectorEffect,p.d,
                p.x,p.y,p.cx,p.cy,p.r,p.rx,p.ry,p.width,p.height]);
        }
        return [el.outerHTML,parts];
    }
    function visit(el, parent) {
        if (++nodes > 144) return false;
        const s = getComputedStyle(el);
        if (s.display === 'none') return true;
        const base = el === root || el === body;
        const svg = el instanceof SVGSVGElement;
        const vector = svg ? vectorPaint(el,s) : null;
        if (svg && !vector) return false;
        if (base) {
            if (s.borderWidth !== '0px' || s.transform !== 'none' ||
                !['hidden','clip'].includes(s.overflowY) &&
                (root.scrollHeight > innerHeight || root.scrollWidth > innerWidth)) return false;
            if (s.backgroundColor !== 'rgba(0, 0, 0, 0)' || s.backgroundImage !== 'none') transparent = false;
        } else if (!svg && !['DIV','SPAN','P','B','STRONG','EM','I','BR','H1','H2','H3','SECTION','HEADER','MAIN','FOOTER'].includes(el.tagName)) return false;
        const pseudo = [getComputedStyle(el,'::first-line'), getComputedStyle(el,'::first-letter')];
        if (el.shadowRoot || s.filter !== 'none' || s.boxShadow !== 'none' || s.textShadow !== 'none' ||
            s.outlineStyle !== 'none' || s.borderImageSource !== 'none' || s.display === 'list-item' ||
            s.webkitBoxReflect !== 'none' || s.perspective !== 'none' ||
            s.scale !== 'none' || s.rotate !== 'none' || s.content !== 'normal' ||
            parseFloat(s.webkitTextStrokeWidth) > 0 || s.textEmphasisStyle !== 'none' ||
            s.textDecorationLine !== 'none' || pseudo.some(p => p.textShadow !== 'none' ||
                p.fontSize !== s.fontSize || p.backgroundImage !== 'none' && p.backgroundImage !== s.backgroundImage) ||
            getComputedStyle(el,'::before').content !== 'none' ||
            getComputedStyle(el,'::after').content !== 'none') return false;
        if (s.transform !== 'none') {
            const m = new DOMMatrixReadOnly(s.transform);
            if (!m.is2D || m.b || m.c || Math.abs(m.a) > 1 || Math.abs(m.d) > 1) return false;
        }
        const r = el.getBoundingClientRect();
        const hidden = parent?.hidden || (!base && s.opacity === '0' && s.display !== 'contents');
        let pad = 3;
        let x = r.left, y = r.top, right = r.right, bottom = r.bottom;
        const text = [];
        for (const n of el.childNodes) {
            if (n.nodeType !== 3 || !n.textContent.trim()) continue;
            if (base) return false;
            pad = Math.max(12, 2 * parseFloat(s.fontSize));
            const range = document.createRange();
            range.selectNodeContents(n);
            const a = range.getBoundingClientRect();
            x = Math.min(x,a.left); y = Math.min(y,a.top);
            right = Math.max(right,a.right); bottom = Math.max(bottom,a.bottom);
            text.push(n.textContent,a.left,a.top,a.width,a.height);
        }
        if (!base && !hidden) { lo = Math.min(lo,y-pad); hi = Math.max(hi,bottom+pad); }
        const box = {el,s,r,parent,text,pseudo,base,vector,hidden,x:x-pad,y:y-pad,right:right+pad,bottom:bottom+pad};
        boxes.push(box);
        if (!svg) for (const child of el.children) {
            if (!visit(child, box)) return false;
        }
        // Opacity, z-order or clipping on an ancestor can change descendants
        // outside the ancestor's own box. Include those in its damage bounds.
        if (parent && !hidden) {
            parent.x = Math.min(parent.x,box.x);
            parent.y = Math.min(parent.y,box.y);
            parent.right = Math.max(parent.right,box.right);
            parent.bottom = Math.max(parent.bottom,box.bottom);
        }
        return true;
    }
    if (window.scrollY || window.scrollX || !visit(root, null)) return 0;
    if (transparent && lo === Infinity) return [];
    if (transparent && hi-lo <= innerHeight*0.65) return [lo, hi];
    if (document.fonts.status !== 'loaded' || !window.getSelection().isCollapsed) return 0;
    const items = [], background = [];
    for (const box of boxes) {
        const {el,s,r,parent,text,pseudo,base,vector,x,y,right,bottom} = box;
        box.id = items.length + background.length;
        // Preserve DOM positions without repainting invisible animations.
        if (box.hidden) { items.push(['',0,0,0,0]); continue; }
        if (el.isContentEditable || (s.clipPath !== 'none' && !/^(inset|polygon)[(]/.test(s.clipPath)) ||
            s.maskImage !== 'none' || s.webkitBackdropFilter !== 'none' ||
            s.mixBlendMode !== 'normal' || s.backgroundClip.includes('text') ||
            (s.backgroundImage !== 'none' && (!/^(repeating-)?(linear|radial|conic)-gradient[(]/.test(s.backgroundImage)
              || /url[(]|image[(]|image-set[(]|paint[(]|element[(]/i.test(s.backgroundImage)))) return 0;
        const key = JSON.stringify([parent?.id,el.tagName,r.left,r.top,r.width,r.height,el.scrollTop,el.scrollLeft,
            s.display,s.visibility,s.position,s.zIndex,s.opacity,s.overflow,s.isolation,s.transform,s.translate,
            s.clipPath,s.transformOrigin,vector,s.padding,s.borderWidth,s.borderStyle,s.borderColor,s.borderRadius,s.backgroundColor,s.backgroundImage,
            s.backgroundSize,s.backgroundPosition,s.backgroundRepeat,s.backgroundOrigin,s.backgroundClip,
            s.backgroundAttachment,s.backgroundBlendMode,s.color,s.webkitTextFillColor,s.font,s.fontVariationSettings,
            s.fontSize,s.fontFamily,s.fontWeight,s.fontStyle,s.fontStretch,s.fontVariant,s.fontKerning,
            s.fontFeatureSettings,s.lineHeight,s.textTransform,s.textAlign,s.direction,s.letterSpacing,
            s.wordSpacing,s.writingMode,s.whiteSpace,s.textRendering,s.order,s.zoom,el.lang,text,
            pseudo.map(p => [p.color,p.webkitTextFillColor,p.backgroundColor,p.font,p.textTransform,
                             p.letterSpacing,p.textDecoration,p.webkitTextStroke])]);
        if ((length += key.length) > 196608) return 0;
        if (base) background.push(key);
        else items.push([key,x,y,right-x,bottom-y]);
    }
    return items.length ? {background:JSON.stringify(background),items,vectors:boxes.some(b=>!!b.vector)} : 0;
    """
}

/// A partial bitmap keeps its original pixel scale. Its offset is in
/// bottom-left Core Image pixels. A new reference needs the complete raster.
struct HTMLMotionCapture: Sendable {
    let bitmap: CGImage?
    var originY: Int? = nil
    var originX = 0
    var layout: HTMLMotionLayout?
    var reference: HTMLMotionReference?

    /// Independent seeks can all patch the same full, unscaled bitmap.
    /// A patch never becomes the reference for another patch.
    func immutableReference(for size: CGSize) -> HTMLMotionReference? {
        guard let layout, originY == nil, let bitmap,
              CGFloat(bitmap.width) == size.width, CGFloat(bitmap.height) == size.height else { return nil }
        return HTMLMotionReference(layout: layout, image: CIImage(cgImage: bitmap), opaque: false)
    }

    func image(raster: CIImage?, size: CGSize) -> CIImage? {
        let bounds = CGRect(origin: .zero, size: size)
        guard let raster else { return reference?.image ?? CIImage(color: .clear).cropped(to: bounds) }
        guard let originY else { return HTMLMotionRenderer.fitted(raster, to: size) }
        let region = raster.transformed(by: CGAffineTransform(translationX: CGFloat(originX), y: CGFloat(originY)))
        if let reference {
            // Replace, including transparent pixels. Source-over alone leaves
            // the old glyphs behind for translucent or disappearing layers.
            let mask = CIImage(color: .white).cropped(to: region.extent)
            return region.applyingFilter("CIBlendWithAlphaMask", parameters: [
                kCIInputMaskImageKey: mask, kCIInputBackgroundImageKey: reference.image
            ]).cropped(to: bounds)
        }
        return region.composited(over: CIImage(color: .clear).cropped(to: bounds))
    }
}
