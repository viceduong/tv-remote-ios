//
//  JoystickSteer.swift
//  TVRemote
//
//  Which arrow a drag from the OK key is asking for. The thumb never lands dead centre and
//  never holds a direction perfectly still, so the decision needs two thresholds: one to
//  engage a steer, a shorter one to keep it — a single boundary makes a resting thumb chatter
//  between neutral and a direction and floods the TV with presses it did not mean.
//

import CoreGraphics

enum JoystickSteer {
    /// Fraction of the OK button's diameter the thumb must travel before a drag steers.
    static let engageRatio: CGFloat = 0.28
    /// The shorter distance it must come back inside to let the steer go again.
    static let releaseRatio: CGFloat = 0.17

    /// The arrow a drag is pointing at, or `nil` while it is still a plain press.
    ///
    /// - Parameters:
    ///   - translation: How far the thumb has moved from where it touched down.
    ///   - diameter: The OK button's width, so the dead zone scales with the control.
    ///   - isEngaged: Whether an arrow is already held, which drops the threshold to the
    ///     release ring.
    static func key(for translation: CGSize, diameter: CGFloat, isEngaged: Bool) -> TVKey? {
        let limit = diameter * (isEngaged ? releaseRatio : engageRatio)
        let dx = translation.width
        let dy = translation.height
        let x = abs(dx)
        let y = abs(dy)
        guard max(x, y) >= limit else { return nil }
        if x >= y { return dx > 0 ? .right : .left }
        return dy > 0 ? .down : .up
    }
}
