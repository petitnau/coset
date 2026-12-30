# Keep the window, launcher and Windows resources on the same release channel.
if(COSET_BUILD STREQUAL "" AND NOT COSET_LOOPBACK_TESTS AND NOT COSET_LOCAL_PREVIEW)
    set(COSET_ICON_PNG "${CMAKE_CURRENT_LIST_DIR}/Icon-128.png")
    set(COSET_ICON_ICO "${CMAKE_CURRENT_LIST_DIR}/Coset.ico")
else()
    set(COSET_ICON_PNG "${CMAKE_CURRENT_LIST_DIR}/IconPreview-128.png")
    set(COSET_ICON_ICO "${CMAKE_CURRENT_LIST_DIR}/CosetPreview.ico")
endif()

function(coset_window_icon target)
    set_source_files_properties("${COSET_ICON_PNG}" PROPERTIES QT_RESOURCE_ALIAS icon.png)
    qt6_add_resources(${target} "${target}_icon" PREFIX "/" FILES "${COSET_ICON_PNG}")
endfunction()
