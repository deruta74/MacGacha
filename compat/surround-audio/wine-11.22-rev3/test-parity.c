/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* MacGacha — https://github.com/deruta74/MacGacha */
/* Compile once per revision, using its own fake HAL and exact patch headers. */
#define main follow_suite
#include <test-follow.c>
#undef main

int main(void)
{
    WAVEFORMATEXTENSIBLE fmt = {.Format.nSamplesPerSec = 48000};
    const AudioDeviceID routes[] = {1, 2, 3, 2, 1};
    struct coreaudio_stream s = {.flow = eRender, .share = AUDCLNT_SHAREMODE_SHARED,
        .dev_id = 1, .follows_default_output = TRUE, .fmt = &fmt.Format, .bufsize_frames = 4800};
    struct start_params start = {(uintptr_t)&s, E_FAIL};
    setenv("MACGACHA_SURROUND", "1", 1);
    macgacha_surround_mix_format(&fmt, 2);
    assert(macgacha_spatial_start(&s) == TRUE && ca_follow_init_ring(&s));
    create_ring(&s);
    assert(!unix_start(&start) && start.result == S_OK);
    for (unsigned i = 0; i < sizeof(routes) / sizeof(*routes); ++i)
    {
        current_device = routes[i];
        macgacha_spatial_refresh(&s, ca_follow_render_route(&s));
        for (unsigned channel = 0; channel < 8; ++channel)
        {
            float pcm[2][480];
            struct { UInt32 count; AudioBuffer buffers[2]; } output = {2, {
                {1, sizeof(pcm[0]), pcm[0]}, {1, sizeof(pcm[1]), pcm[1]}}};
            AudioTimeStamp time = {0};
            AudioUnitRenderActionFlags flags = 0;
            set_test_volume(&s, i == 3 ? 0.f : .75f, unity, unity);
            submit_impulse(&s, channel);
            fail_after_first_pull = i == 4 && channel == 7;
            assert(!macgacha_spatial_render(&s, &flags, &time, 0, 480, (AudioBufferList *)&output));
            assert(!s.held_frames && fwrite(pcm, sizeof(pcm), 1, stdout) == 1);
        }
    }
    fake_dispose(s.unit);
    macgacha_spatial_dispose(&s);
    release_ring(&s);
    return 0;
}
