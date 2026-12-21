// Pack a Scratch project into a standalone TurboWarp HTML so it can be run in
// a browser and timed on the same machine as the C runtime.
const fs = require("fs");
const Packager = require("@turbowarp/packager");

async function main() {
  const [input, output] = process.argv.slice(2);
  if (!input || !output) {
    console.error("usage: pack.js <project.sb3> <out.html>");
    process.exit(2);
  }
  const data = fs.readFileSync(input);
  const loadedProject = await Packager.loadProject(data);
  const packager = new Packager.Packager();
  packager.project = loadedProject;
  packager.options.target = "html";
  packager.options.autoplay = true;
  packager.options.fps = 30;
  packager.options.app.scale = 1;
  const result = await packager.package();
  fs.writeFileSync(output, result.data);
  console.log("wrote", output, fs.statSync(output).size, "bytes");
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
