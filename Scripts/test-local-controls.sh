#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/main.swift" <<'SWIFT'
import Foundation
import CoreGraphics
let canvas = CGContext(data:nil,width:360,height:780,bitsPerComponent:8,bytesPerRow:1440,
    space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
canvas.translateBy(x:0,y:780)
canvas.scaleBy(x:1,y:-1)
@MainActor func image() -> LocalControls { LocalControls(canvas.makeImage()!)! }
@MainActor func clear() {
    canvas.setFillColor(red:0,green:0,blue:0,alpha:1)
    canvas.fill(CGRect(x:0,y:0,width:360,height:780))
}
clear()
precondition(image().find(.send) == nil && image().find(.heart) == nil)
canvas.setFillColor(red:1,green:1,blue:1,alpha:1)
canvas.fillEllipse(in:CGRect(x:320,y:340,width:16,height:16))
canvas.fillEllipse(in:CGRect(x:332,y:340,width:16,height:16))
canvas.move(to:CGPoint(x:321,y:352))
canvas.addLine(to:CGPoint(x:334,y:366))
canvas.addLine(to:CGPoint(x:347,y:352))
canvas.closePath()
canvas.fillPath()
precondition(image().find(.heart) != nil)
clear()
canvas.setStrokeColor(red:1,green:1,blue:1,alpha:1)
canvas.setLineWidth(3)
canvas.strokeEllipse(in:CGRect(x:324,y:64,width:16,height:16))
canvas.move(to:CGPoint(x:338,y:78))
canvas.addLine(to:CGPoint(x:344,y:84))
canvas.strokePath()
precondition(image().find(.lens) != nil)
clear()
canvas.setFillColor(red:0,green:0.45,blue:1,alpha:1)
canvas.fillEllipse(in:CGRect(x:318,y:440,width:28,height:28))
precondition(image().find(.send) == nil)
canvas.move(to:CGPoint(x:332,y:447))
canvas.addLine(to:CGPoint(x:332,y:461))
canvas.strokePath()
precondition(image().find(.send) == nil)
canvas.move(to:CGPoint(x:326,y:454))
canvas.addLine(to:CGPoint(x:332,y:448))
canvas.addLine(to:CGPoint(x:338,y:454))
canvas.strokePath()
precondition(image().find(.send) != nil)
print("Local icon fixtures passed")
SWIFT
swiftc -swift-version 6 Examples/CellUseDemo/LocalControls.swift "$tmp/main.swift" -o "$tmp/controls"
"$tmp/controls"
