@{
    # 波长域通用大表：模型参数、零阶复数 S11/S21、透反相位差、总功率与分域吸收
    Task         = 'LN-ITO-LN'
    Study        = 'std1'
    NameTemplate = '{model}'

    Use = @(
        @{ Module = 'bigtable' }
    )
}
