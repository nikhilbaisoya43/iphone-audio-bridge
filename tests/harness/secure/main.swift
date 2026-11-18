// Security harness for shared/SecureLink.swift. Compiled against the REAL shared/*.swift.
// In-memory stores only. Prints PASS/FAIL per check and a final result line.
import CryptoKit
import Foundation

var failures = 0
var passes = 0
func check(_ cond: Bool, _ msg: String) {
    print((cond ? "PASS " : "FAIL ") + msg)
    if cond { passes += 1 } else { failures += 1 }
}

func kb(_ k: SymmetricKey) -> Data { k.withUnsafeBytes { Data($0) } }

func sends(_ e: [LinkEvent]) -> [Packet] {
    e.compactMap { if case .send(let p) = $0 { return p }; return nil }
}
func firstSend(_ e: [LinkEvent], _ t: PacketType) -> Packet? { sends(e).first { $0.type == t } }
func estab(_ e: [LinkEvent]) -> (SecureSession, PairedPeer, Bool)? {
    for x in e { if case .established(let s, let p, let b) = x { return (s, p, b) } }
    return nil
}
func promptCode(_ e: [LinkEvent]) -> String? {
    for x in e { if case .pairingPrompt(let c, _) = x { return c } }
    return nil
}
func phoneCode(_ e: [LinkEvent]) -> String? {
    for x in e { if case .pairingCode(let c) = x { return c } }
    return nil
}
func endedReason(_ e: [LinkEvent]) -> String? {
    for x in e { if case .pairingEnded(let r) = x { return r } }
    return nil
}
func versionMismatch(_ e: [LinkEvent]) -> UInt16? {
    for x in e { if case .versionMismatch(let v) = x { return v } }
    return nil
}
func hasPrompt(_ e: [LinkEvent]) -> Bool { promptCode(e) != nil }

func secHelloPayload(version: UInt16, id: Data, eph: Data) -> Packet {
    var d = Data()
    d.appendBE(version)
    d.appendBE(UInt32(0))
    return Packet(type: .secHello, payload: d + id + eph)
}

let audio = Packet.audio(seq: 3, ts: 99, payload: Data([1, 2, 3]))
let phoneKey = try! MemoryIdentityStore().identity()
let macKey = try! MemoryIdentityStore().identity()
let phoneID = secureDeviceID(phoneKey.publicKey)
let macID = secureDeviceID(macKey.publicKey)

// MARK: (a) happy path: pairing, same code, crosswise keys, audio round trip

let macStore = MemoryPairingStore()
let phoneStore = MemoryPairingStore()
let phone = PhoneHandshake(identity: phoneKey, pairings: phoneStore, name: "Test iPhone")
let mac = MacHandshake(identity: macKey, pairings: macStore, name: "Test Mac")

let e0 = phone.start(now: 0)
let hello1 = sends(e0)[0]

// (c) unpaired deviceID -> secReject(notPaired)
let m1 = mac.receive(hello1, now: 0)
check(sends(m1).first?.type == .secReject && sends(m1).first?.payload.first == 1,
      "(c) unpaired deviceID -> secReject reason notPaired")

let p1 = phone.receive(sends(m1)[0], now: 0)
check(firstSend(p1, .pairCommit) != nil, "phone starts pairing on the same connection after notPaired")

let m2 = mac.receive(firstSend(p1, .pairCommit)!, now: 0)
check(firstSend(m2, .pairKey) != nil, "Mac answers pairCommit with pairKey")

let p2 = phone.receive(firstSend(m2, .pairKey)!, now: 0)
let phoneCodeA = phoneCode(p2)
let m3 = mac.receive(firstSend(p2, .pairReveal)!, now: 0)
let macCodeA = promptCode(m3)
check(phoneCodeA != nil && phoneCodeA == macCodeA,
      "(a) same 6-digit code on both sides (\(phoneCodeA ?? "nil") / \(macCodeA ?? "nil"))")
check(phoneCodeA?.count == 6 && phoneCodeA!.allSatisfy { $0.isNumber }, "(a) code is 6 decimal digits")

let m4 = mac.receive(firstSend(p2, .secHello)!, now: 0)
check(m4.isEmpty, "Mac holds the handshake until the user decides")

let m5 = mac.decide(allow: true, now: 0)
guard let (macSess, macPeer, macPaired) = estab(m5) else { fatalError("no Mac session after Allow") }
let p3 = phone.receive(firstSend(m5, .secAccept)!, now: 0)
check(p3.isEmpty, "phone waits for the sealed pairResult")
guard let (phoneSess, phonePeer, phonePaired) = estab(phone.receive(firstSend(m5, .sealed)!, now: 0)) else {
    fatalError("no phone session after pairResult")
}
check(macPaired && phonePaired, "(a) both sides report paired on the first session")
check(macPeer.id == phoneID && phonePeer.id == macID, "(a) peers carry the right deviceIDs")
check(kb(phoneSess.sendKey) == kb(macSess.recvKey) && kb(macSess.sendKey) == kb(phoneSess.recvKey),
      "(a) session keys equal crosswise")
check(macStore.peer(id: phoneID) != nil, "(a) Mac stored the phone")
check(phoneStore.peer(id: macID) != nil, "(a) phone stored the Mac after the ok result")
let sealedAudio = phoneSess.seal(audio)!
check(macSess.open(sealedAudio) == audio, "(a) audio packet round-trips phone -> Mac")
check(phoneSess.open(macSess.seal(Packet.volume(0.5))!) == Packet.volume(0.5), "(a) volume round-trips Mac -> phone")

// (a2) reconnect with the stored pairings: plain secHello, secAccept, keys crosswise
let phone2 = PhoneHandshake(identity: phoneKey, pairings: phoneStore, name: "Test iPhone")
let mac2 = MacHandshake(identity: macKey, pairings: macStore, name: "Test Mac")
let h2 = mac2.receive(phone2.start(now: 0).first.flatMap { if case .send(let p) = $0 { return p }; return nil }!, now: 0)
guard let (macS2, _, macPaired2) = estab(h2) else { fatalError("no normal session") }
guard let (phoneS2, _, phonePaired2) = estab(phone2.receive(firstSend(h2, .secAccept)!, now: 0)) else {
    fatalError("phone did not establish on reconnect")
}
check(!macPaired2 && !phonePaired2, "(a2) reconnect: established without re-pairing")
check(kb(phoneS2.sendKey) == kb(macS2.recvKey) && kb(macS2.sendKey) == kb(phoneS2.recvKey),
      "(a2) reconnect session keys equal crosswise")

// (a3) deny path
do {
    let mp = MemoryPairingStore(), mm = MemoryPairingStore()
    let ph = PhoneHandshake(identity: phoneKey, pairings: mp, name: "P")
    let mc = MacHandshake(identity: macKey, pairings: mm, name: "M")
    _ = ph.start(now: 0)
    _ = ph.receive(SecWire.secReject(reason: 1, version: 2), now: 0)
    let k = mc.receive(SecWire.pairCommit(key: phoneKey.publicKey.rawRepresentation,
                                          commit: PairingCode.commitment(nonce: Data(count: 0), publicKey: Data()),
                                          name: "P"), now: 0)
    _ = k
    // Real flow for the deny path.
    let mc2 = MacHandshake(identity: macKey, pairings: mm, name: "M")
    let ph2 = PhoneHandshake(identity: phoneKey, pairings: mp, name: "P")
    _ = ph2.start(now: 0)
    let c2 = ph2.receive(SecWire.secReject(reason: 1, version: 2), now: 0)
    let mk = mc2.receive(firstSend(c2, .pairCommit)!, now: 0)
    let pk = ph2.receive(firstSend(mk, .pairKey)!, now: 0)
    _ = mc2.receive(firstSend(pk, .pairReveal)!, now: 0)
    let denied = mc2.decide(allow: false, now: 0)
    check(endedReason(denied) != nil && firstSend(denied, .pairResult)?.payload.first == 1,
          "(a3) Deny -> plain pairResult(denied) and pairing ends")
    let phoneSawDeny = ph2.receive(firstSend(denied, .pairResult)!, now: 0)
    check(endedReason(phoneSawDeny) != nil && mp.peer(id: macID) == nil, "(a3) phone shows denial and stores nothing")
    check(mm.peer(id: phoneID) == nil, "(a3) Mac stores nothing after Deny")
}

// MARK: (b) MITM substitutes keys in pairing -> codes differ

do {
    let mp = MemoryPairingStore(), mm = MemoryPairingStore()
    let ph = PhoneHandshake(identity: phoneKey, pairings: mp, name: "P")
    let mc = MacHandshake(identity: macKey, pairings: mm, name: "M")
    let attackerPhoneKey = try! MemoryIdentityStore().identity()    // A, shown to the Mac
    let attackerMacKey = try! MemoryIdentityStore().identity()     // M_a, shown to the phone
    _ = ph.start(now: 0)
    _ = ph.receive(SecWire.secReject(reason: 1, version: 2), now: 0)  // phone sends its real pairCommit (intercepted)
    let nonceA = secureRandom(32)
    let forgedCommit = PairingCode.commitment(nonce: nonceA, publicKey: attackerPhoneKey.publicKey.rawRepresentation)
    _ = mc.receive(SecWire.pairCommit(key: attackerPhoneKey.publicKey.rawRepresentation, commit: forgedCommit,
                                      name: "Phone"), now: 0)
    let forgedPairKey = SecWire.pairKey(key: attackerMacKey.publicKey.rawRepresentation,
                                        nonce: secureRandom(32), name: "Mac")
    let phoneSide = ph.receive(forgedPairKey, now: 0)
    let codePhone = phoneCode(phoneSide)
    let codeMac = promptCode(mc.receive(SecWire.pairReveal(nonce: nonceA), now: 0))
    check(codePhone != nil && codeMac != nil && codePhone != codeMac,
          "(b) MITM: codes differ (phone \(codePhone ?? "nil"), Mac \(codeMac ?? "nil"))")
}

// MARK: (d) tampering and wrong key

let sealedFirst = phoneS2.seal(audio)!               // counter 0 on the reconnect session
var tamperedCT = sealedFirst
tamperedCT.payload[tamperedCT.payload.count - 1] ^= 0x01
check(macS2.open(tamperedCT) == nil, "(d) tampered ciphertext/tag rejected")
var tamperedHdr = sealedFirst
tamperedHdr.seq = 7
check(macS2.open(tamperedHdr) == nil, "(d) tampered outer header rejected")
var tamperedCtr = sealedFirst
tamperedCtr.payload[7] ^= 0x01
check(macS2.open(tamperedCtr) == nil, "(d) tampered counter rejected")
let wrong = SecureSession(sendKey: SymmetricKey(size: .bits256), recvKey: SymmetricKey(size: .bits256))
check(wrong.open(sealedFirst) == nil, "(d) wrong key rejected")
check(macS2.open(sealedFirst) == audio, "(d) untampered packet still opens (rejections did not consume it)")
check(macS2.droppedCount >= 3, "(d) drops are counted (\(macS2.droppedCount))")

// MARK: (e) replay window

check(macS2.open(sealedFirst) == nil, "(e) replay of an earlier sealed packet rejected")
let q = (0..<6).map { i in phoneS2.seal(Packet.audio(seq: UInt16(i), ts: 0, payload: Data([UInt8(i)])))! }
check(macS2.open(q[5]) != nil, "(e) newest of a burst accepted")
check(macS2.open(q[3]) != nil, "(e) out-of-order within window accepted")
check(macS2.open(q[3]) == nil, "(e) the same out-of-order packet is rejected the second time")
check(macS2.open(q[0]) != nil, "(e) older packet still inside the window accepted once")
check(macS2.open(q[0]) == nil, "(e) and rejected on repeat")
let far = (0..<70).map { _ in phoneS2.seal(audio)! }
check(macS2.open(far.last!) != nil, "(e) packet 70 ahead accepted")
check(macS2.open(q[1]) == nil, "(e) packet older than the 64-wide window rejected")

// MARK: (f) bad reveal aborts pairing

do {
    let mm = MemoryPairingStore()
    let mc = MacHandshake(identity: macKey, pairings: mm, name: "M")
    let nP = secureRandom(32)
    let commit = PairingCode.commitment(nonce: nP, publicKey: phoneKey.publicKey.rawRepresentation)
    _ = mc.receive(SecWire.pairCommit(key: phoneKey.publicKey.rawRepresentation, commit: commit, name: "P"), now: 0)
    let r = mc.receive(SecWire.pairReveal(nonce: secureRandom(32)), now: 0)  // not the committed nonce
    check(!hasPrompt(r) && endedReason(r) != nil && firstSend(r, .pairResult)?.payload.first == 1,
          "(f) wrong commitment reveal -> pairing aborted, no code shown")
    check(mm.peer(id: phoneID) == nil, "(f) nothing stored after an aborted pairing")
}

// MARK: (g) version mismatch

do {
    let mg = MemoryPairingStore()
    mg.save(PairedPeer(key: phoneKey.publicKey, name: "P"))
    let mc = MacHandshake(identity: macKey, pairings: mg, name: "M")
    let eph = X25519Private().publicKey.rawRepresentation
    let r = mc.receive(secHelloPayload(version: 1, id: phoneID, eph: eph), now: 0)
    let rej = firstSend(r, .secReject)
    check(rej?.payload.count == 3 && rej?.payload[0] == 2 && rej?.payload[1] == 0 && rej?.payload[2] == 2,
          "(g) Mac: version 1 hello -> secReject(versionMismatch, macVersion 2)")
    let ph = PhoneHandshake(identity: phoneKey, pairings: MemoryPairingStore(), name: "P")
    _ = ph.start(now: 0)
    check(versionMismatch(ph.receive(Packet(type: .secReject, payload: Data([2, 0, 3])), now: 0)) == 3,
          "(g) phone: secReject(versionMismatch) reports the Mac's version")
}

// MARK: (x) pairing attempts are rate-limited (3 per minute) and a plain v1 hello is refused

do {
    let mm = MemoryPairingStore()
    let mc = MacHandshake(identity: macKey, pairings: mm, name: "M")
    let commit = PairingCode.commitment(nonce: Data(count: 32), publicKey: phoneKey.publicKey.rawRepresentation)
    let cmd = SecWire.pairCommit(key: phoneKey.publicKey.rawRepresentation, commit: commit, name: "P")
    _ = mc.receive(cmd, now: 0)
    _ = mc.receive(cmd, now: 1)
    _ = mc.receive(cmd, now: 2)
    let fourth = mc.receive(cmd, now: 3)
    check(firstSend(fourth, .pairResult)?.payload.first == 1, "(x) fourth pairing attempt within a minute is refused")
    check(mc.receive(Packet.hello(name: "old"), now: 4).contains { if case .legacyPeer = $0 { return true }; return false },
          "(x) plain v1 hello is reported as a legacy peer")
}

// MARK: (y) the pairing window expires after 60 s

do {
    let mm = MemoryPairingStore()
    let mc = MacHandshake(identity: macKey, pairings: mm, name: "M")
    let nP = Data(count: 32)
    let commit = PairingCode.commitment(nonce: nP, publicKey: phoneKey.publicKey.rawRepresentation)
    _ = mc.receive(SecWire.pairCommit(key: phoneKey.publicKey.rawRepresentation, commit: commit, name: "P"), now: 0)
    _ = mc.receive(SecWire.pairReveal(nonce: nP), now: 0)
    check(endedReason(mc.tick(now: 61)) != nil, "(y) unanswered pairing expires after 60 s")
    check(mc.decide(allow: true, now: 61).isEmpty, "(y) Allow after expiry does nothing")
    check(mm.peer(id: phoneID) == nil, "(y) nothing stored after expiry")
}

print("HARNESS RESULT: \(failures == 0 ? "ALL PASS" : "\(failures) FAILED") (\(passes) passed)")
exit(failures == 0 ? 0 : 1)
