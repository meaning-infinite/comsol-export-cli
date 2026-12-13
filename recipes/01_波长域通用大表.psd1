@{
    # 波长域通用大表：模型参数、零阶复数 S11/S21、透反相位差、总功率、分域吸收与端口 1 面内波矢
    Task         = 'LN-ITO-LN'
    Study        = 'std1'
    NameTemplate = '{model}'

    Use = @(
        @{
            Module     = 'bigtable'
            Params     = 'all'   # 随解记录 L_ITO_val 等模型参数
            AbsDomains = 'auto'  # 按启用的 ITO 材料选域，适用于有、无 PMMA 的模型
            AbsExpr    = 'ewfd.Qh'
            Expr = @(
                'try_catch(sqrt(abs(ewfd.kModex_1)^2+abs(ewfd.kModey_1)^2)/ewfd.k0,NaN)'
                'try_catch(real(ewfd.kModex_1/ewfd.k0),NaN)'
                'try_catch(real(ewfd.kModey_1/ewfd.k0),NaN)'
            )
            Cols = @('port1_kpar_over_k0', 'port1_kx_over_k0', 'port1_ky_over_k0')
        }
    )
}
