# As linux.rb, but the Ractors share 4 VMs.
load "#{__dir__}/linux.rb"

ractor_on_linux('linux-shared', vms: 4)
