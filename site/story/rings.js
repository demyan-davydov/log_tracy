// What is written in the pictures, as one picture for Woodcut.setText: in the rings of the logs, lines of the log the films of
// the page show; under them, the words on the slips of the solved cases.
const lines = [
  '10:30:47.918 MSRV CDS  info  Container 1001 published for /media/usb0',
  '10:37:14.229 VEHS CAN  debug VehicleState speed=82.0 km/h rpm=1989',
  '10:37:14.230 PWRM PORT warn  Port USB2: over-current detected',
  '10:37:14.230 HMI  REND debug Frame 232340 rendered in 11 ms',
  '10:37:14.232 SYSM KERN info  usb 1-1.2: USB disconnect, device number 4',
  '10:37:16.131 MSRV CDS  error Search failed: NoSuchContainer',
  '10:37:14.233 NAVI MAP  info  Tile 13/8623/5599 loaded in 3 ms (cache)',
  '10:37:14.236 USBM MNT  warn  Lazy unmount of /media/usb0, 3 open files',
  '10:37:15.114 USBM MNT  info  Mounted ROADTRIP at /media/usb1',
  '10:37:16.132 MPLY PL   error ContainerError in the playlist worker',
  '10:37:15.120 MIDX SCAN info  Rescan skipped: volume already known',
  '10:37:15.803 AUDM MIX  debug Mixer period 190855: 482 frames',
  '10:37:16.130 MPLY PL   info  Playlist open: MediaServer/usb0',
  '10:37:16.129 BTMG LINK info  Paired phone: RSSI -55 dBm',
  '10:37:16.134 MPLY PL   error Playlist error: state IDLE',
  '10:37:16.133 MSRV HTTP warn  Request aborted by the client',
  '10:37:16.133 MPLY NET  error Send failed: ConnectionRefused',
  '10:37:16.135 MPLY PL   warn  Retry 1 of 96 in 466 ms',
  '10:37:16.521 MPLY PL   warn  Retry 2 of 96 in 459 ms',
  '10:37:16.137 HMI  MEDI error Browse device_list_path.usb failed',
  '10:37:16.970 MPLY PL   warn  Retry 3 of 96 in 396 ms',
  '10:37:17.424 MPLY PL   warn  Retry 4 of 96 in 412 ms',
  '10:37:16.137 CLIM HVAC debug cabin=22.3 C target=21.5 C fan=1',
  '10:37:17.866 MPLY PL   warn  Retry 5 of 96 in 458 ms',
];

// The kinds of bugs, in the order of cases.js, and the one of this story
const words = ['1947', 'Race', 'Leak', 'Loop', 'Deadlock', 'Reopened', 'Heisenbug', 'Sorry, not a bug', 'Feature?'];

export async function writing() {
  const picture = new OffscreenCanvas(2048, 2560), g = picture.getContext('2d', { alpha: false });
  await Promise.all([document.fonts.load('60px Mono'), document.fonts.load('60px "Tracy Cut"')]).catch(() => {});
  g.fillStyle = '#000'; g.fillRect(0, 0, 2048, 2560);
  g.fillStyle = g.strokeStyle = '#fff'; g.lineWidth = 3.5; g.font = '57px Mono, monospace';
  lines.forEach((line, i) => { const y = (i + .78) * 2048 / lines.length; g.fillText(line, 0, y); g.strokeText(line, 0, y); });
  g.textAlign = 'center';
  words.forEach((word, i) => {
    const font = size => g.font = `${size}px "Tracy Cut", sans-serif`; font(150);
    font(Math.min(150, 150 * 590 / g.measureText(word).width));
    g.fillText(word, (i % 3 + .5) * 2048 / 3, 2048 + (Math.floor(i / 3) + .82) * 512 / 3);
  });
  return picture;
}
