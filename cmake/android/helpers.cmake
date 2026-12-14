include_guard(GLOBAL)

include(helpers_common)

function(set_target_properties_obs target)
  cmake_parse_arguments(PARSE_ARGV 0 _STPO "" "" "PROPERTIES")

  while(_STPO_PROPERTIES)
    list(POP_FRONT _STPO_PROPERTIES key value)
    set_property(TARGET ${target} PROPERTY ${key} "${value}")
  endwhile()

  get_target_property(target_type ${target} TYPE)

  if(target_type STREQUAL MODULE_LIBRARY)
    set_target_properties(${target} PROPERTIES PREFIX "lib")
  endif()

  if(target_type STREQUAL SHARED_LIBRARY OR target_type STREQUAL MODULE_LIBRARY)
    install(
      TARGETS ${target}
      LIBRARY DESTINATION "${OBS_LIBRARY_DESTINATION}" COMPONENT Runtime
      PUBLIC_HEADER DESTINATION "${OBS_INCLUDE_DESTINATION}" COMPONENT Development EXCLUDE_FROM_ALL
    )
  endif()

  target_install_resources(${target})
endfunction()

function(target_install_resources target)
  if(NOT EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/data")
    return()
  endif()

  get_target_property(target_type ${target} TYPE)
  if(target_type STREQUAL MODULE_LIBRARY AND NOT target STREQUAL obs-studio)
    set(target_destination "${OBS_DATA_DESTINATION}/obs-modules/core/${target}")
  else()
    set(target_destination "${OBS_DATA_DESTINATION}/${target}")
  endif()

  install(DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}/data/" DESTINATION "${target_destination}" COMPONENT Runtime)
endfunction()

function(target_add_resource target resource)
  if(ARGN)
    set(target_destination "${ARGN}")
  else()
    set(target_destination "${OBS_DATA_DESTINATION}/${target}")
  endif()

  install(FILES "${resource}" DESTINATION "${target_destination}" COMPONENT Runtime)
endfunction()

function(target_export target)
  set(exclude_variant "")
  _target_export(${target})
endfunction()
