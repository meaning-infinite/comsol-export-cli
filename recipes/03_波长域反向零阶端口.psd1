@{
    # 端口 2 单独激励。以同一几何、波长和模式约定与端口 1 的已有复系数配对。
    Task         = '反向零阶端口'
    Study        = 'std1'
    NameTemplate = '{model}_反向零阶'
    Use = @(
        @{
            Module = 'table'
            Name = 'reverse_ports'
            Expr = @(
                '(c_const/real(freq))/1[nm]', 'sim_xy/1[nm]', 'r/1[nm]',
                'theta_inc/1[deg]', 'dne', 'dno', 'ewfd.Pin/1[W]',
                'real(ewfd.S12)', 'imag(ewfd.S12)', 'real(ewfd.S22)', 'imag(ewfd.S22)'
            )
            Cols = @(
                'lambda_nm', 'sim_xy_nm', 'r_nm', 'theta_inc_deg', 'dne_val', 'dno_val', 'Pin_W',
                'S12_re', 'S12_im', 'S22_re', 'S22_im'
            )
        }
    )
}
