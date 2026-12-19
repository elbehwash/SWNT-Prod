// The console and the simulator have their own ports on this machine.
document.getElementById('console').href = location.protocol + '//' + location.hostname + ':8090/';
document.getElementById('sim').href = 'http://' + location.hostname + ':8070/';
