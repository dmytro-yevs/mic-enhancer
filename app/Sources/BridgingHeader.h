// Exposes the engine C API and the app's C helpers to Swift.
#include "voice_chain.h" // found via HEADER_SEARCH_PATHS from engine/Engine.xcconfig
#include "Audio/SPSCRing.h"
#include "Audio/RealtimeSupport.h"
#include "Audio/MeterHistory.h"
#include "Audio/TakeRecorder.h"
