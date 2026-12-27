# Cross-build the Windows x64 Qt desktop from an LLVM-MinGW toolchain,
# the MSYS2 CLANG64 Qt kit and matching native Qt host tools.
set(CMAKE_SYSTEM_NAME Windows)
set(CMAKE_SYSTEM_PROCESSOR x86_64)

get_filename_component(_default_sdk "${CMAKE_CURRENT_LIST_DIR}/../.build/windows-cross" ABSOLUTE)
set(COSET_WINDOWS_SDK "${_default_sdk}" CACHE PATH "Directory containing llvm, msysqt and qt-macos")
list(APPEND CMAKE_TRY_COMPILE_PLATFORM_VARIABLES COSET_WINDOWS_SDK)
set(_triple "${COSET_WINDOWS_SDK}/llvm/bin/x86_64-w64-mingw32")
set(CMAKE_C_COMPILER "${_triple}-clang")
set(CMAKE_CXX_COMPILER "${_triple}-clang++")
set(CMAKE_RC_COMPILER "${_triple}-windres")
set(CMAKE_AR "${_triple}-ar")
set(CMAKE_RANLIB "${_triple}-ranlib")
set(CMAKE_STRIP "${_triple}-strip")

set(_qt "${COSET_WINDOWS_SDK}/msysqt/clang64")
set(QT_HOST_PATH "${COSET_WINDOWS_SDK}/qt-macos" CACHE PATH "Native Qt with moc and rcc")
set(Qt6_DIR "${_qt}/lib/cmake/Qt6" CACHE PATH "Target Qt CMake directory")
set(CMAKE_FIND_ROOT_PATH "${_qt}" "${COSET_WINDOWS_SDK}/llvm/x86_64-w64-mingw32")
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE ONLY)
