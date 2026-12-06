@{
    Task = '特征频率'
    Study = 'std1'
    NameTemplate = '{model}_特征频率'
    Export = @(
        @{
            Type = 'global'
            Name = 'eigenfrequencies'
            Expr = @('real(freq)/1[THz]', 'imag(freq)/1[GHz]', '(c_const/real(freq))/1[nm]', 'real(freq)/(2*abs(imag(freq)))')
            Cols = @('freq_real_THz', 'freq_imag_GHz', 'lambda_nm', 'Q')
        }
    )
}
