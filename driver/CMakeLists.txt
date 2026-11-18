cmake_minimum_required(VERSION 3.20)
project(iPhoneAudio LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_OSX_DEPLOYMENT_TARGET "12.0" CACHE STRING "" FORCE)
set(CMAKE_OSX_ARCHITECTURES "arm64;x86_64" CACHE STRING "" FORCE)

include(FetchContent)
FetchContent_Declare(
  libASPL
  GIT_REPOSITORY https://github.com/gavv/libASPL.git
  GIT_TAG v3.1.2
  GIT_SHALLOW TRUE
)
set(ASPL_BUILD_EXAMPLES OFF CACHE BOOL "" FORCE)
set(ASPL_BUILD_TESTS OFF CACHE BOOL "" FORCE)
FetchContent_MakeAvailable(libASPL)

add_library(iPhoneAudio MODULE src/Plugin.cpp src/BridgeDevices.cpp src/ConnProperty.cpp src/ModeProperty.cpp src/AudioProperty.cpp)
target_include_directories(iPhoneAudio PRIVATE ${CMAKE_CURRENT_SOURCE_DIR}/src)
target_link_libraries(iPhoneAudio PRIVATE libASPL)
target_compile_options(iPhoneAudio PRIVATE -Wall -Wextra)
set_target_properties(iPhoneAudio PROPERTIES
  PREFIX ""
  BUNDLE TRUE
  BUNDLE_EXTENSION driver
  OUTPUT_NAME iPhoneAudio
  MACOSX_BUNDLE_INFO_PLIST ${CMAKE_CURRENT_SOURCE_DIR}/Info.plist.in
  MACOSX_BUNDLE_BUNDLE_NAME iPhoneAudio
  MACOSX_BUNDLE_GUI_IDENTIFIER com.hasslefree.iphoneaudio.driver
)
add_custom_command(TARGET iPhoneAudio POST_BUILD
  COMMAND codesign --force -s - "$<TARGET_BUNDLE_DIR:iPhoneAudio>"
  VERBATIM
)
