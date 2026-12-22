#pragma once

#include <atomic>
#include <cstdint>

#include <spdlog/spdlog.h>

#include <ORGStochasticDI/StochasticLighting.h>

namespace org::stochasticdi::detail {

// The size one graph's resources were made at (Options::renderSize, read at the build), which its frames must have. A frame of
// another size would read and write past the resources, or leave part of them stale, with no sign of it. The first such frame
// of the graph is logged as an error. Any thread.
class FrameSizeCheck {
public:
    void SetSize(uint32_t width, uint32_t height) {
        m_width = width;
        m_height = height;
    }

    bool Accepts(const Frame& frame) const {
        if (frame.width == m_width && frame.height == m_height) return true;
        if (!m_reported.exchange(true)) {
            spdlog::error("Stochastic lighting: the frame is {}x{} but the graph's resources were made at {}x{} "
                "(stochastic::Options::renderSize). Its passes skip such frames; rebuild the graph when the render size changes",
                frame.width, frame.height, m_width, m_height);
        }
        return false;
    }

private:
    uint32_t m_width = 0, m_height = 0;
    mutable std::atomic<bool> m_reported{ false };
};

} // namespace org::stochasticdi::detail
