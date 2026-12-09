require "./spec_helper"

describe Prism::NoiseMath do
  it "produces strictly periodic 2D gradient, worley, and ridged noise across tile seams" do
    eps = 1e-9
    p2_a = Prism::NoiseMath.gnoise2_periodic(0.0, 0.37, 4.0)
    p2_b = Prism::NoiseMath.gnoise2_periodic(1.0, 0.37, 4.0)
    (p2_a - p2_b).abs.should be_close(0.0, eps)

    w_a = Prism::NoiseMath.worley2_edge_periodic(0.25, 0.0, 5.0)
    w_b = Prism::NoiseMath.worley2_edge_periodic(0.25, 1.0, 5.0)
    (w_a[0] - w_b[0]).abs.should be_close(0.0, eps)
    (w_a[1] - w_b[1]).abs.should be_close(0.0, eps)

    r_a = Prism::NoiseMath.ridged_fbm2(0.0, 1.0, 6.0, 4)
    r_b = Prism::NoiseMath.ridged_fbm2(1.0, 0.0, 6.0, 4)
    (r_a - r_b).abs.should be_close(0.0, eps)
  end

  it "produces periodic 3D value, perlin, and worley noise without integer overflow" do
    v_a = Prism::NoiseMath.periodic_fbm3(0.0, 0.4, 0.7, 4, 3)
    v_b = Prism::NoiseMath.periodic_fbm3(1.0, 0.4, 0.7, 4, 3)
    (v_a - v_b).abs.should be_close(0.0, 1e-9)

    w_a = Prism::NoiseMath.periodic_worley3(0.2, 0.0, 0.5, 4)
    w_b = Prism::NoiseMath.periodic_worley3(0.2, 1.0, 0.5, 4)
    (w_a - w_b).abs.should be_close(0.0, 1e-9)

    p3 = Prism::NoiseMath.periodic_perlin3(0.31, 0.72, 0.19, 8)
    p3.should be >= 0.0
    p3.should be <= 1.0
  end
end
