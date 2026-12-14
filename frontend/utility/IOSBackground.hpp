#pragma once

#include <functional>

namespace IOSBackground {
void Begin();
void End();
bool GPUSupported();
void SetExpirationHandler(std::function<void()> handler);
} // namespace IOSBackground
