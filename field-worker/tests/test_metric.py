"""Single-view rectangle metrology against synthetic cameras with known geometry."""
import numpy as np
import pytest

from mwrld_field.metric import aspect_sensitivity, intrinsics_from_35mm, rectangle_aspect
from mwrld_field.synthetic import Camera


def _quad(camera: Camera, w: float, h: float, u0: float = 0.0) -> np.ndarray:
    world = np.array([[u0, h, 0], [u0 + w, h, 0], [u0 + w, 0, 0], [u0, 0, 0]], float)
    return camera.project(world)


@pytest.mark.parametrize("position,target", [
    ((8.0, 1.6, 20.0), (8.0, 5.0, 0.0)),     # square-on, looking up (like a gable-end photo)
    ((-4.0, 1.6, 9.0), (10.0, 5.0, 0.0)),    # strongly oblique, looking along the wall
    ((25.0, 1.4, 7.0), (12.0, 6.0, 0.0)),    # oblique from the other side
])
def test_recovers_rectangle_aspect_with_true_intrinsics(position, target):
    w, h = 17.33, 9.9
    cam = Camera(position, target, focal_px=1630, size=(4032, 3024))
    k, _, _ = cam.matrices()
    m = rectangle_aspect(_quad(cam, w, h), k)
    assert m.aspect == pytest.approx(w / h, rel=1e-6)
    assert m.orthogonality_deg == pytest.approx(90, abs=1e-4)


def test_focal_error_and_tap_noise_bounds():
    w, h = 23.0, 9.9
    cam = Camera((-3.0, 1.6, 10.0), (12.0, 5.5, 0.0), focal_px=1630, size=(4032, 3024))
    k, _, _ = cam.matrices()
    quad = _quad(cam, 14.0, h, u0=9.0)
    # a 5 % focal error moves an oblique view's aspect by a few percent, never wildly
    assert aspect_sensitivity(quad, k, 0.05) < 0.06
    rng = np.random.default_rng(3)
    errs = [abs(rectangle_aspect(quad + rng.normal(0, 3, quad.shape), k).aspect / (14.0 / h) - 1) for _ in range(50)]
    assert np.median(errs) < 0.02


def test_intrinsics_from_35mm_matches_iphone_ultrawide_scale():
    k = intrinsics_from_35mm(14, 4032, 3024)
    assert k[0, 0] == pytest.approx(1630.7, abs=0.5)
    assert (k[0, 2], k[1, 2]) == (2016, 1512)


def _true_vps(cam: Camera):
    k, rot, _ = cam.matrices()
    # world (S frame) axes u=(1,0,0), v=(0,1,0) seen by the camera
    return k, k @ (rot @ np.array([1.0, 0, 0])), k @ (rot @ np.array([0, 1.0, 0]))


def test_plane_from_vanishing_points_recovers_metric_homography():
    from mwrld_field.metric import map_point, plane_from_vanishing_points
    cam = Camera((26.0, 1.6, 8.0), (14.0, 5.0, 0.0), focal_px=1630, size=(4032, 3024))
    k, vpu, vpv = _true_vps(cam)
    w, top, plinth = 23.0, 10.47, 0.25
    corner = cam.project(np.array([[w, plinth, 0], [w, top, 0]]))
    pose = plane_from_vanishing_points(k, vpu, vpv, [(tuple(corner[0]), (w, plinth)), (tuple(corner[1]), (w, top))],
                                       u_direction_hint=tuple(corner[0] - cam.project(np.array([[w - 1, plinth, 0]]))[0]))
    assert pose.orthogonality_deg == pytest.approx(90, abs=1e-6)
    for u, v in [(3.0, 2.0), (11.5, 9.0), (20.0, 0.5)]:
        assert np.allclose(map_point(pose.h_surface_to_image, (u, v)), cam.project(np.array([[u, v, 0]]))[0], atol=1e-6)


def test_vanishing_points_from_rendered_facade_lines():
    import cv2
    from mwrld_field.metric import detect_segments, fit_vanishing_point
    from mwrld_field.synthetic import make_facade, render
    facade = make_facade(23.0, 10.5)
    cam = Camera((26.0, 1.6, 9.0), (13.0, 5.0, 0.0), focal_px=1630, size=(4032, 3024))
    k, vpu, vpv = _true_vps(cam)
    gray = cv2.cvtColor(render(facade, cam), cv2.COLOR_BGR2GRAY)
    seg = detect_segments(gray)
    # start 5 % off along each vanishing direction
    for truth in (vpu, vpv):
        guess = truth / np.linalg.norm(truth) + np.array([0.0, 0.0, 0.0])
        guess = guess * np.array([1.0, 1.05, 1.0])
        vp, inl, rms = fit_vanishing_point(seg, guess)
        ray_true, ray_fit = np.linalg.inv(k) @ truth, np.linalg.inv(k) @ vp
        angle = np.degrees(np.arccos(abs(ray_true @ ray_fit) / np.linalg.norm(ray_true) / np.linalg.norm(ray_fit)))
        assert inl.sum() > 20 and angle < 0.3


def test_parallel_planes_recover_projection_depth_and_heights():
    """A wing (offset 0) and a pavilion projecting 0.6 m, with different eave heights, from one view."""
    from mwrld_field.metric import orientation_from_vanishing_points, solve_parallel_planes
    cam = Camera((8.0, 1.6, 18.0), (11.0, 6.0, 0.0), focal_px=1630, size=(4032, 3024))
    k, vpu, vpv = _true_vps(cam)
    d, uj, w, p, e_wing, e_pav = 0.6, 13.0, 22.24, 0.3, 10.4, 11.1
    world = {"L-p": (0, p, 0), "L-e": (0, e_wing, 0), "J-p": (uj, p, d), "J-e": (uj, e_pav, d),
             "R-p": (w, p, d), "R-e": (w, e_pav, d)}
    img = {name: tuple(cam.project(np.array([xyz]))[0]) for name, xyz in world.items()}
    r1, r2, n, ortho = orientation_from_vanishing_points(k, vpu, vpv, img["L-p"], img["L-e"],
                                                        np.subtract(img["R-p"], img["L-p"]))
    anchors = [
        {"name": "L-p", "image": img["L-p"], "u": 0.0, "v": p, "offset": 0.0},
        {"name": "L-e", "image": img["L-e"], "u": 0.0, "v": "eWing", "offset": 0.0},
        {"name": "J-p", "image": img["J-p"], "u": "uJ", "v": p, "offset": "d"},
        {"name": "J-e", "image": img["J-e"], "u": "uJ", "v": "ePav", "offset": "d"},
        {"name": "R-p", "image": img["R-p"], "u": w, "v": p, "offset": "d"},
        {"name": "R-e", "image": img["R-e"], "u": w, "v": "ePav", "offset": "d"},
    ]
    sol = solve_parallel_planes(k, r1, r2, anchors)
    assert sol.values["d"] == pytest.approx(d, abs=1e-6)
    assert sol.values["uJ"] == pytest.approx(uj, abs=1e-6)
    assert sol.values["eWing"] == pytest.approx(e_wing, abs=1e-6)
    assert sol.values["ePav"] == pytest.approx(e_pav, abs=1e-6)
    assert max(sol.residual_px.values()) < 1e-6
