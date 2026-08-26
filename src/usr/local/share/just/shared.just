set quiet
set minimum-version := '1.55.0'
set script-interpreter := ['/usr/bin/env', 'bash']

export CONTAINERS := quote(config_directory() / 'containers')
