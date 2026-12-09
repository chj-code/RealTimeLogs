import AppKit
import Foundation

let root = URL(fileURLWithPath: CommandLine.arguments[1])
let svg = """
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024">
 <defs><linearGradient id="bg" x2="0" y2="1"><stop stop-color="#174D86"/><stop offset="1" stop-color="#0C2047"/></linearGradient></defs>
 <rect x="64" y="64" width="896" height="896" rx="205" fill="url(#bg)"/>
 <rect x="206" y="252" width="612" height="520" rx="72" fill="#122A4E" stroke="#BEEFFF" stroke-width="20"/>
 <g fill="#5CDEED"><circle cx="267" cy="315" r="13"/><circle cx="309" cy="315" r="13"/><circle cx="351" cy="315" r="13"/></g>
 <path d="M224 374H800" stroke="#BEEFFF" stroke-opacity=".22" stroke-width="12"/>
 <path d="M282 448L346 510L282 572" fill="none" stroke="#5CDEED" stroke-width="38" stroke-linecap="round" stroke-linejoin="round"/>
 <g fill="none" stroke="#E9F6FF" stroke-width="26" stroke-linecap="round"><path d="M432 448H704"/><path d="M432 510H632"/><path d="M432 572H672"/></g>
 <path d="M282 678H462" stroke="#5CDEED" stroke-width="26" stroke-linecap="round"/>
</svg>
"""
let branding = root.appendingPathComponent("assets/branding")
try svg.write(to: branding.appendingPathComponent("app_logo.svg"), atomically: true, encoding: .utf8)
func color(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
 NSColor(srgbRed: CGFloat((hex >> 16) & 255)/255, green: CGFloat((hex >> 8) & 255)/255, blue: CGFloat(hex & 255)/255, alpha: alpha)
}
func line(_ points: [NSPoint], _ width: CGFloat, _ stroke: NSColor) {
 let p=NSBezierPath();p.move(to:points[0]);for point in points.dropFirst(){p.line(to:point)}
 p.lineWidth=width;p.lineCapStyle = .round;p.lineJoinStyle = .round;stroke.setStroke();p.stroke()
}
func render(_ size: Int) -> Data {
 let rep=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:size,pixelsHigh:size,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
 NSGraphicsContext.saveGraphicsState();NSGraphicsContext.current=NSGraphicsContext(bitmapImageRep:rep)
 let transform=NSAffineTransform();transform.translateX(by:0,yBy:CGFloat(size));transform.scaleX(by:CGFloat(size)/1024,yBy:-CGFloat(size)/1024);transform.concat()
 let base=NSBezierPath(roundedRect:NSRect(x:64,y:64,width:896,height:896),xRadius:205,yRadius:205)
 NSGradient(starting:color(0x174D86),ending:color(0x0C2047))!.draw(in:base,angle:90)
 let window=NSBezierPath(roundedRect:NSRect(x:206,y:252,width:612,height:520),xRadius:72,yRadius:72)
 color(0x122A4E).setFill();window.fill();color(0xBEEFFF).setStroke();window.lineWidth=20;window.stroke()
 for x in [267,309,351]{ color(0x5CDEED).setFill();NSBezierPath(ovalIn:NSRect(x:x-13,y:302,width:26,height:26)).fill() }
 line([NSPoint(x:224,y:374),NSPoint(x:800,y:374)],12,color(0xBEEFFF,alpha:0.22))
 line([NSPoint(x:282,y:448),NSPoint(x:346,y:510),NSPoint(x:282,y:572)],38,color(0x5CDEED))
 for (y,end) in [(448,704),(510,632),(572,672)]{line([NSPoint(x:432,y:y),NSPoint(x:end,y:y)],26,color(0xE9F6FF))}
 line([NSPoint(x:282,y:678),NSPoint(x:462,y:678)],26,color(0x5CDEED))
 NSGraphicsContext.restoreGraphicsState()
 return rep.representation(using:.png,properties:[:])!
}
var images: [(Int,Data)]=[]
for size in [16,24,32,48,64,128,256,512,1024] {
 let data=render(size);images.append((size,data))
 if [16,32,64,128,256,512,1024].contains(size) {
   try data.write(to:root.appendingPathComponent("macos/Runner/Assets.xcassets/AppIcon.appiconset/app_icon_\(size).png"))
 }
 if size==1024 {try data.write(to:branding.appendingPathComponent("app_logo_1024.png"))}
}
// Windows ICO directory entries embedding lossless PNG images.
func u16(_ n:Int)->Data{Data([UInt8(n&255),UInt8((n>>8)&255)])}
func u32(_ n:Int)->Data{Data([UInt8(n&255),UInt8((n>>8)&255),UInt8((n>>16)&255),UInt8((n>>24)&255)])}
let icoImages=images.filter{$0.0<=256}
var ico=Data();ico.append(u16(0));ico.append(u16(1));ico.append(u16(icoImages.count))
var offset=6+icoImages.count*16
for (size,data) in icoImages {
 ico.append(Data([size==256 ? 0 : UInt8(size),size==256 ? 0 : UInt8(size),0,0]));ico.append(u16(1));ico.append(u16(32));ico.append(u32(data.count));ico.append(u32(offset));offset+=data.count
}
for (_,data) in icoImages {ico.append(data)}
try ico.write(to:root.appendingPathComponent("windows/runner/resources/app_icon.ico"))
print("Generated FlutterAppConsole SVG, PNG, macOS icons and Windows ICO")
