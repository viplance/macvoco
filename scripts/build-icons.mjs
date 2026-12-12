import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, writeFileSync, rmSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

const root = fileURLToPath(new URL('../', import.meta.url));
const catalog = root + 'MacVoco/Assets.xcassets/';
const output = catalog + 'AppIcon.appiconset/';
const master = root + 'Design/AppIcon/MacVoco-master.png';

mkdirSync(output, { recursive: true });
mkdirSync(root + 'Design/AppIcon', { recursive: true });

if (!existsSync(master)) {
  // Generate a crisp 1024x1024 macOS app icon via Swift CoreGraphics if master does not exist yet.
  const swiftCode = `
import AppKit
let size = 1024
let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let rect = NSRect(x: 0, y: 0, width: size, height: size)
let path = NSBezierPath(roundedRect: rect.insetBy(dx: 76, dy: 76), xRadius: 200, yRadius: 200)
let grad = NSGradient(colors: [
    NSColor(calibratedRed: 0.08, green: 0.12, blue: 0.24, alpha: 1.0),
    NSColor(calibratedRed: 0.14, green: 0.36, blue: 0.68, alpha: 1.0),
    NSColor(calibratedRed: 0.22, green: 0.68, blue: 0.78, alpha: 1.0)
])!
grad.draw(in: path, angle: -55)

// Waveform bars
NSColor.white.withAlphaComponent(0.95).setFill()
let barWidths: CGFloat = 56
let heights: [CGFloat] = [180, 340, 500, 340, 180]
let spacing: CGFloat = 96
let startX = CGFloat(size) / 2.0 - (CGFloat(heights.count - 1) * spacing) / 2.0
for (i, h) in heights.enumerated() {
    let x = startX + CGFloat(i) * spacing - barWidths / 2.0
    let y = (CGFloat(size) - h) / 2.0
    let bar = NSBezierPath(roundedRect: NSRect(x: x, y: y, width: barWidths, height: h), xRadius: 28, yRadius: 28)
    bar.fill()
}
NSGraphicsContext.restoreGraphicsState()
let data = rep.representation(using: .png, properties: [:])!
try data.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
`;
  execFileSync('swift', ['-module-cache-path', '/tmp/macvoco-module-cache', '-e', swiftCode, master], { stdio: 'inherit' });
}

const info = { author: 'xcode', version: 1 };
const images = [];
for (const size of [16, 32, 128, 256, 512]) {
  for (const scale of [1, 2]) {
    const pixels = size * scale;
    const basename = `icon_${size}x${size}${scale === 2 ? '@2x' : ''}`;
    const filename = basename + '.png';
    execFileSync('sips', ['-z', String(pixels), String(pixels), master, '--out', output + filename], { stdio: 'ignore' });
    images.push({ idiom: 'mac', size: `${size}x${size}`, scale: `${scale}x`, filename });
  }
}
writeFileSync(catalog + 'Contents.json', JSON.stringify({ info }, null, 2) + '\n');
writeFileSync(output + 'Contents.json', JSON.stringify({ images, info }, null, 2) + '\n');
console.log('Generated all 10 macOS AppIcon slots for MacVoco.');
