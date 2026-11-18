// Scratch test: drain/push helpers from AudioProperty.h over the real RingBuffer.h types.
#include "AudioProperty.h"
#include "BridgeDevices.h"
#include "RingBuffer.h"

#include <aspl/Context.hpp>
#include <aspl/Tracer.hpp>

#include <cstdio>
#include <cstring>
#include <memory>
#include <vector>

using namespace iphoneaudio;

static int failures = 0;
#define CHECK(cond, name) do { if (cond) { std::printf("PASS %s\n", name); } else { std::printf("FAIL %s (line %d)\n", name, __LINE__); ++failures; } } while (0)

template <typename Ring>
static void writeSeq(Ring& ring, std::size_t count, float start)
{
    std::vector<float> v(count);
    for (std::size_t i = 0; i < count; ++i) v[i] = start + static_cast<float>(i);
    ring.write(v.data(), count);
}

int main()
{
    static_assert(kPcmoMaxFrames == 4096, "cap is 4096 frames");

    // 1. Drain caps at 4096 frames (2 ch) = 8192 samples.
    {
        auto ring = std::make_unique<RingA>();
        writeSeq(*ring, 5000 * 2, 0.0f);
        std::vector<float> dst(kPcmoMaxFrames * kRingAChannels);
        std::size_t n = DrainRingFrames(*ring, dst.data(), kPcmoMaxFrames, kRingAChannels);
        CHECK(n == 8192, "drain caps at 4096 frames (8192 samples)");
        CHECK(n == 0 || dst[n - 1] == 8191.0f, "drain returns first 8192 samples in order");
        n = DrainRingFrames(*ring, dst.data(), kPcmoMaxFrames, kRingAChannels);
        CHECK(n == (5000 - 4096) * 2, "remaining 904 frames available on next drain");
        CHECK(dst[0] == 8192.0f, "second drain continues sequence");
    }

    // 2. Empty ring returns 0.
    {
        auto ring = std::make_unique<RingA>();
        std::vector<float> dst(kPcmoMaxFrames * kRingAChannels, -1.0f);
        std::size_t n = DrainRingFrames(*ring, dst.data(), kPcmoMaxFrames, kRingAChannels);
        CHECK(n == 0, "drain on empty ring returns 0");
        CHECK(dst[0] == -1.0f, "drain on empty ring writes nothing (no zero-fill)");
    }

    // 3. Wrap-around on a small ring (capacity 16).
    {
        SpscFloatRing<16> ring;
        std::vector<float> dst(16);
        writeSeq(ring, 12, 0.0f);
        std::size_t n = DrainRingFrames(ring, dst.data(), 6, 2); // 6 frames max = 12 samples
        CHECK(n == 12, "small ring drain 12 samples");
        writeSeq(ring, 10, 100.0f); // write index now 22 -> wraps the 16-slot buffer
        n = DrainRingFrames(ring, dst.data(), 8, 2); // 8 frames max = 16 samples; only 10 buffered
        bool ok = n == 10;
        for (std::size_t i = 0; ok && i < n; ++i) ok = dst[i] == 100.0f + static_cast<float>(i);
        CHECK(ok, "wrap-around returns correct samples across buffer end");
    }

    // 4. Odd sample count is aligned down to whole frames.
    {
        SpscFloatRing<16> ring;
        std::vector<float> dst(16);
        writeSeq(ring, 5, 0.0f);
        std::size_t n = DrainRingFrames(ring, dst.data(), 8, 2);
        CHECK(n == 4, "odd sample count drains only whole frames (4 of 5)");
    }

    // 5. Push drops overflow, never blocks.
    {
        auto ring = std::make_unique<RingB>();
        std::vector<float> payload(70000);
        for (std::size_t i = 0; i < payload.size(); ++i) payload[i] = static_cast<float>(i);
        std::size_t written = 0;
        bool ok = PushRingBytes(*ring, payload.data(), payload.size() * sizeof(float), &written);
        CHECK(ok && written == RingB::Capacity, "push to full ring reports capacity written and drops the rest");
        std::vector<float> out(RingB::Capacity);
        std::size_t n = ring->read(out.data(), out.size()); // consumer side of ring B for check
        CHECK(n == RingB::Capacity && out[0] == 0.0f && out.back() == 65535.0f,
            "push keeps the oldest-fitting prefix, drops overflow");
    }

    // 6. Push into a partially-full ring drops only the excess.
    {
        SpscFloatRing<16> ring;
        std::vector<float> a(10, 1.0f), b(10, 2.0f);
        std::size_t written = 0;
        PushRingBytes(ring, a.data(), a.size() * 4, &written);
        bool ok = written == 10;
        PushRingBytes(ring, b.data(), b.size() * 4, &written);
        ok = ok && written == 6;
        CHECK(ok, "push into partially full ring writes only free space");
    }

    // 7. Odd byte sizes are rejected and leave the ring untouched.
    {
        SpscFloatRing<16> ring;
        const unsigned char raw[16] = {0};
        bool allRejected = true;
        for (std::size_t bytes : {1u, 2u, 3u, 5u, 7u, 13u}) {
            std::size_t written = 99;
            bool ok = PushRingBytes(ring, raw, bytes, &written);
            allRejected = allRejected && !ok && written == 0;
        }
        CHECK(allRejected, "non-multiple-of-4 byte sizes rejected");
        std::size_t written = 0;
        CHECK(ring.drain(nullptr, 0, 1) == 0 && PushRingBytes(ring, raw, 4, &written) && written == 1,
            "4-byte payload accepted after rejects (ring not corrupted)");
    }

    // 8. Unaligned payload pointer is handled (memcpy path).
    {
        SpscFloatRing<16> ring;
        float src[4] = {1.5f, 2.5f, 3.5f, 4.5f};
        unsigned char buf[17];
        std::memcpy(buf + 1, src, sizeof(src));
        std::size_t written = 0;
        bool ok = PushRingBytes(ring, buf + 1, sizeof(src), &written);
        std::vector<float> out(4);
        std::size_t n = ring.drain(out.data(), 4, 1);
        CHECK(ok && written == 4 && n == 4 && out[0] == 1.5f && out[3] == 4.5f, "unaligned payload pointer");
    }

    // ---- New: item 1, ring B latency guard on the real public input handler ----

    // 9a. 1 s buffered (48000 mono) -> one public read trims to 60 ms and returns the newest.
    {
        auto rings = std::make_shared<BridgeRings>();
        RingIOHandler pub(rings, true, nullptr);
        writeSeq(rings->toPublic, 48000, 0.0f);
        std::vector<float> out(512, -1.0f);
        pub.OnReadClientInput(nullptr, nullptr, 0.0, 1.0, out.data(), 512 * sizeof(float));
        CHECK(rings->toPublic.trimCount() == 1, "ring B 1 s backlog: exactly one trim");
        CHECK(out[0] == 45120.0f && out[511] == 45631.0f,
            "ring B 1 s backlog: read starts at newest-60ms boundary (45120), not stale audio");
        std::vector<float> rest(4096, -1.0f);
        std::size_t n = rings->toPublic.read(rest.data(), rest.size());
        CHECK(n == 2880 - 512 && rest[0] == 45632.0f && rest[n - 1] == 47999.0f,
            "ring B 1 s backlog: remaining audio is the newest samples, <= 60 ms");
    }

    // 9b. Under 200 ms (including exactly 200 ms) never trims, steady state included.
    {
        auto rings = std::make_shared<BridgeRings>();
        RingIOHandler pub(rings, true, nullptr);
        writeSeq(rings->toPublic, 9600, 0.0f); // exactly 200 ms: not "more than" 200 ms
        std::vector<float> out(512, -1.0f);
        pub.OnReadClientInput(nullptr, nullptr, 0.0, 1.0, out.data(), 512 * sizeof(float));
        bool ok = rings->toPublic.trimCount() == 0 && out[0] == 0.0f && out[511] == 511.0f;
        float produced = 9600.0f;
        float expect = 512.0f;
        for (int i = 0; ok && i < 2000; ++i) { // ~20 s of 10 ms cycles, consumer keeps pace
            writeSeq(rings->toPublic, 480, produced);
            produced += 480.0f;
            pub.OnReadClientInput(nullptr, nullptr, 0.0, 2.0 + i, out.data(), 480 * sizeof(float));
            ok = out[0] == expect && out[479] == expect + 479.0f;
            expect += 480.0f;
        }
        CHECK(ok && rings->toPublic.trimCount() == 0, "ring B under 200 ms: never trims, samples contiguous");
    }

    // ---- New: item 2, ring A stale-audio skip in the pcmo drain ----

    // 9c. 1 s stale stereo (96000 samples) -> drain returns only the newest 100 ms.
    {
        auto ring = std::make_unique<RingA>();
        writeSeq(*ring, 96000, 0.0f);
        std::vector<float> dst(kPcmoMaxFrames * kRingAChannels, -1.0f);
        std::size_t n = DrainRingFrames(*ring, dst.data(), kPcmoMaxFrames, kRingAChannels);
        CHECK(n == 8192 && n <= 9600 && dst[0] == 86400.0f && dst[n - 1] == 94591.0f,
            "ring A 1 s stale: first drain returns samples from the newest 100 ms only");
        CHECK(ring->trimCount() == 1, "ring A 1 s stale: exactly one trim");
        std::size_t rest = DrainRingFrames(*ring, dst.data(), kPcmoMaxFrames, kRingAChannels);
        CHECK(rest == 9600 - 8192 && dst[0] == 94592.0f && dst[rest - 1] == 95999.0f,
            "ring A 1 s stale: remaining 100 ms ends at the newest sample");
    }

    // 9d. Exactly 500 ms buffered in ring A (48000 samples) -> no trim, normal drain.
    {
        auto ring = std::make_unique<RingA>();
        writeSeq(*ring, 48000, 0.0f);
        std::vector<float> dst(kPcmoMaxFrames * kRingAChannels, -1.0f);
        std::size_t n = DrainRingFrames(*ring, dst.data(), kPcmoMaxFrames, kRingAChannels);
        CHECK(n == 8192 && dst[0] == 0.0f && ring->trimCount() == 0,
            "ring A at 500 ms: no trim, drain starts at oldest sample");
    }

    // ---- New: item 4, internal device refuses IO while the property transport is on ----
    {
        auto context = std::make_shared<aspl::Context>(
            std::make_shared<aspl::Tracer>(aspl::Tracer::Mode::Noop));
        BridgeDevices devices = CreateBridgeDevices(context);
        const AudioObjectID id = devices.internalDevice->GetID();
        Boolean willDo = 0;
        Boolean inPlace = 0;
        devices.internalDevice->WillDoIOOperation(id, 1, kAudioServerPlugInIOOperationReadInput,
            &willDo, &inPlace);
        const bool before = willDo != 0;

        EnterPropertyTransport(*devices.rings);
        willDo = 1;
        inPlace = 1;
        devices.internalDevice->WillDoIOOperation(id, 1, kAudioServerPlugInIOOperationReadInput,
            &willDo, &inPlace);
        const bool during = willDo != 0;
        CHECK(before && !during, "internal device: WillDoIO true before transport, refused during");

        devices.rings->propertyTransport.store(false);
        willDo = 0;
        devices.internalDevice->WillDoIOOperation(id, 1, kAudioServerPlugInIOOperationReadInput,
            &willDo, &inPlace);
        const bool afterRelease = willDo != 0;
        willDo = 0;
        devices.internalDevice->WillDoIOOperation(id, 1, kAudioServerPlugInIOOperationWriteMix,
            &willDo, &inPlace);
        const bool writeAfterRelease = willDo != 0;
        CHECK(afterRelease && writeAfterRelease,
            "internal device: IO allowed again after transport is released (conn=0)");
    }

    std::printf("%s (%d failures)\n", failures == 0 ? "ALL PASS" : "FAILURES", failures);
    return failures == 0 ? 0 : 1;
}
