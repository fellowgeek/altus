const menuButton = document.querySelector(".nav-toggle");
const nav = document.querySelector(".main-nav");
const mobile = window.matchMedia("(max-width: 767px)");

function closeMenu() {
  nav.classList.remove("is-open");
  menuButton.setAttribute("aria-expanded", "false");
}

function setMenuLayout() {
  closeMenu();
  nav.classList.add("enhanced");
  menuButton.hidden = !mobile.matches;
}

setMenuLayout();
mobile.addEventListener("change", setMenuLayout);

menuButton.addEventListener("click", () => {
  const open = nav.classList.toggle("is-open");
  menuButton.setAttribute("aria-expanded", String(open));
});

nav.addEventListener("click", (event) => {
  if (event.target.closest("a")) closeMenu();
});

document.addEventListener("keydown", (event) => {
  if (event.key === "Escape" && nav.classList.contains("is-open")) {
    closeMenu();
    menuButton.focus();
  }
});

const viewSwitch = document.querySelector(".view-switch");
if (viewSwitch) {
  const buttons = viewSwitch.querySelectorAll("[data-view]");
  viewSwitch.hidden = false;
  for (const button of buttons) {
    button.setAttribute("aria-controls", button.dataset.view + "-view");
    button.addEventListener("click", () => {
      for (const option of buttons) {
        const selected = option === button;
        option.setAttribute("aria-pressed", String(selected));
        document.getElementById(option.dataset.view + "-view").hidden = !selected;
      }
    });
  }
}

const sky = document.querySelector(".hero");
if (sky) {
  const motion = window.matchMedia(
    "(prefers-reduced-motion: no-preference) and (hover: hover) and (pointer: fine)",
  );
  const scenery = sky.querySelector(".sky");
  function shiftClouds(x, y) {
    scenery.style.setProperty("--sky-x", x * 3 + "px");
    scenery.style.setProperty("--sky-y", y * 2 + "px");
    scenery.style.setProperty("--mist-x", x * -18 + "px");
    scenery.style.setProperty("--mist-y", y * -8 + "px");
  }
  sky.addEventListener("pointermove", (event) => {
    if (!motion.matches) return;
    const bounds = sky.getBoundingClientRect();
    shiftClouds(
      ((event.clientX - bounds.left) / bounds.width) * 2 - 1,
      ((event.clientY - bounds.top) / bounds.height) * 2 - 1,
    );
  });
  sky.addEventListener("pointerleave", () => shiftClouds(0, 0));
}
