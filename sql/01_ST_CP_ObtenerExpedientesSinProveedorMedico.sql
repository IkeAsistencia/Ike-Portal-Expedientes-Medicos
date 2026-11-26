-- =====================================================================
-- SP: dbo.ST_CP_ObtenerExpedientesSinProveedorMedico
-- Pantalla: Expedientes (listado + filtros)
-- Compatible con SQL Server 2012 (sin CREATE OR ALTER, sin STRING_SPLIT).
-- Requiere haber corrido antes 00_create_types.sql.
--
-- Esta pantalla trabaja 8 subservicios, cada uno con su propio
-- subsistema de datos en el sistema central (mapeo confirmado contra la base real,
-- "Puntos a modificar.docx" de Cabina Médica, octubre 2026):
--   226 "Referencias Médicas"            -> dbo.S2_ReferciasMedicas
--   376 "Segunda Opinión"                -> dbo.S2_SegundaOpinion
--   377 "Check Up"                       -> dbo.Check_Up / cPerfilCheckUp
--   383 "CONSULTA MÉDICA EN CONSULTORIO" -> dbo.S2_ReferciasMedicas (misma tabla que 226)
--   403 "Renta de Equipo Médico"         -> dbo.s2_RentaEquipoMedico
--   404 "Enfermería a Domicilio"         -> dbo.s2_EnfermeriaDomicilio
--   420 "Plan Visión"                    -> dbo.s2_cPuntoVision / s2_cPaqueteDescPuntoVision
--   432 "Envío de Medicamentos"          -> dbo.s2_EnvioDeMedicamentos
--
-- OJO -- 226 "Referencias Médicas" había quedado EXCLUIDO del combo
-- Subservicio en el frontend (SUBSERVICIOS_EXCLUIDOS en
-- app/repositories/catalogos_repo.py, decisión del 2026-10-12, "pausado").
-- El documento de Cabina Médica que pide este cambio sí incluye
-- "Referencia" entre los servicios de primer contacto -- se agregó aquí
-- al SP porque así se pidió explícitamente, pero falta confirmar con el
-- negocio si esa pausa ya se levantó; si no, el combo seguirá sin
-- mostrarlo aunque el SP ya lo traiga.
--
-- Un expediente solo se considera "sin proveedor médico" si, además de
-- estar en dbo.Expediente con clEstatus=0, YA tiene su fila registrada
-- en el subsistema que le corresponde según su subservicio -- si el sistema central
-- todavía no la creó, el expediente no está listo para escalarse aquí.
-- Cualquier otro subservicio (Ambulancia, Consulta Médica Virtual,
-- Médico a Domicilio, etc.) queda fuera de esta pantalla por completo.
--
-- Los alias de columnas se limpiaron (sin espacios/acentos) para que
-- sean más fáciles de consumir desde Python. Mapa:
--   'Fecha de apertura del servicio' -> FechaAperturaServicio
--   'Tipo de servicio'               -> TipoServicio
--   'Tipo de subservicio'            -> TipoSubservicio
--   'Nombre de titular'              -> NombreTitular
--   'Nombre de paciente'             -> NombrePaciente (sale de la tabla del subsistema de
--                                        cada subservicio -- ver Especialidad más abajo)
--   'Fecha asignacion cita'          -> FechaAsignacionProveedor  (OJO: es la fecha en que
--                                        se asignó el proveedor -PE.FechaAsignacion-, no la
--                                        fecha de la cita médica)
--   'Fecha de Cita'                  -> FechaCita  (solo existe el dato para 226/383
--                                        -S2_ReferciasMedicas.Cita-, 377 -Check_Up.FechaCita-,
--                                        403 -s2_RentaEquipoMedico.FechaIniciio, así está
--                                        escrito en la tabla real- y 404
--                                        -s2_EnfermeriaDomicilio.FechaInicio-; 420/376/432
--                                        no tienen ese campo en su subsistema, queda NULL)
--   'Número telefonico del usuario'  -> Telefono
--   'Correo del Usuario'             -> Email
--
-- Especialidad: solo 226/383 (catálogo dbo.cEspecialidad), 377 (perfil de
-- Check Up) y 420 (paquete de Plan Visión) tienen un dato equivalente a
-- "especialidad" en su subsistema. Para 376/403/404/432 no hay un campo
-- así -- queda NULL.
--
-- QUERY DINÁMICO (en vez de nuevos índices): todos los parámetros son
-- opcionales. El patrón "@param IS NULL OR columna = @param" obliga al
-- optimizador a considerar ambos casos y en la práctica le estorba para
-- usar los índices que YA existen en la base (que es grande y no se
-- pueden agregar índices nuevos). Aquí se arma el SELECT completo como
-- texto y se ejecuta con sp_executesql, agregando cada condición SOLO
-- cuando el parámetro correspondiente viene con valor -- así el plan que
-- genera SQL Server para, por ejemplo, "sin filtro de cuenta" nunca
-- incluye la rama "OR E.clCuenta IN (...)" que no aplica. Los VALORES
-- siguen viajando como parámetros de sp_executesql (nunca concatenados
-- como texto), así que no hay riesgo de inyección SQL -- lo único
-- "dinámico" es qué pedazos de texto (fijos, no armados con datos del
-- usuario) se incluyen.
-- =====================================================================
IF OBJECT_ID('dbo.ST_CP_ObtenerExpedientesSinProveedorMedico', 'P') IS NOT NULL
    DROP PROCEDURE dbo.ST_CP_ObtenerExpedientesSinProveedorMedico;
GO

CREATE PROCEDURE dbo.ST_CP_ObtenerExpedientesSinProveedorMedico
    @clExpediente  INT           = NULL,
    @fechaInicio   DATE          = NULL,
    @fechaFin      DATE          = NULL,
    @clServicio    INT           = NULL,
    @clSubServicio INT           = NULL,
    @Cuenta        dbo.IntList   READONLY
AS
BEGIN
    SET NOCOUNT ON;

    -- @fechaFin se empuja al día siguiente a las 00:00 (tope superior
    -- EXCLUSIVO) porque FechaApertura trae hora -- "<= @fechaFin" (que SQL
    -- Server trata como medianoche) perdería los expedientes abiertos
    -- después de las 00:00 de ese mismo día. Se calcula aquí, fuera del
    -- texto dinámico, y se manda como parámetro ya resuelto.
    DECLARE @fechaFinExclusiva DATETIME = CASE WHEN @fechaFin IS NULL THEN NULL ELSE DATEADD(DAY, 1, CAST(@fechaFin AS DATETIME)) END;

    DECLARE @sql    NVARCHAR(MAX);
    DECLARE @filtros NVARCHAR(MAX) = N'';

    -- Cada condición es texto FIJO (ninguna arma el valor del parámetro
    -- como texto) -- solo se decide si esa línea entra o no al query final.
    IF @clExpediente IS NOT NULL
        SET @filtros += N'        AND E.clExpediente = @p_clExpediente' + CHAR(10);

    -- Filtro de fecha "sargable": antes comparaba
    -- CAST(E.FechaApertura AS DATE) >= @fechaInicio -- el CAST sobre la
    -- columna impide usar un índice por rango. Se compara E.FechaApertura
    -- directo contra el parámetro.
    IF @fechaInicio IS NOT NULL
        SET @filtros += N'        AND E.FechaApertura >= @p_fechaInicio' + CHAR(10);

    IF @fechaFinExclusiva IS NOT NULL
        SET @filtros += N'        AND E.FechaApertura < @p_fechaFinExclusiva' + CHAR(10);

    IF @clServicio IS NOT NULL
        SET @filtros += N'        AND E.clServicio = @p_clServicio' + CHAR(10);

    IF @clSubServicio IS NOT NULL
        SET @filtros += N'        AND E.clSubServicio = @p_clSubServicio' + CHAR(10);

    IF EXISTS (SELECT 1 FROM @Cuenta)
        SET @filtros += N'        AND E.clCuenta IN (SELECT Value FROM @p_Cuenta)' + CHAR(10);

    SET @sql = N'
    SELECT
        CAST(E.FechaApertura AS DATE)                                                        AS FechaAperturaServicio,
        E.FechaApertura                                                                        AS FechaAperturaCompleta,
        E.clExpediente                                                                        AS Expediente,
        E.clSubServicio                                                                        AS ClSubServicio,
        C.Nombre                                                                               AS Cuenta,
        S.dsServicio                                                                            AS TipoServicio,
        SS.dsSubservicio                                                                        AS TipoSubservicio,
        CONCAT(E.NombreUsrPF, '' '', ISNULL(E.ApellidoPaternoPF, ''''), '' '', ISNULL(E.ApellidoMaternoPF, '''')) AS NombreTitular,
        CASE E.clSubServicio
            WHEN 420 THEN PV.Nombre
            WHEN 377 THEN CKP.NombreBene
            WHEN 376 THEN SO.NombreBeneficiario
            WHEN 403 THEN REM.NombrePaciente
            WHEN 404 THEN ED.NombrePaciente
            WHEN 432 THEN EM.Paciente
            ELSE RM.NombrePaciente   -- 226/383
        END                                                                                     AS NombrePaciente,
        CASE E.clSubServicio
            WHEN 420 THEN PPV.dsPaqueteDesc
            WHEN 377 THEN PKU.dsPerfil
            WHEN 376 THEN NULL
            WHEN 403 THEN NULL
            WHEN 404 THEN NULL
            WHEN 432 THEN NULL
            ELSE ESP.dsEspecialidad   -- 226/383
        END                                                                                     AS Especialidad,
        CASE E.clSubServicio
            WHEN 420 THEN VE.dsEntFed
            WHEN 377 THEN KE.dsEntFed
            WHEN 376 THEN OE.dsEntFed
            WHEN 403 THEN RE.dsEntFed
            WHEN 404 THEN DE.dsEntFed
            WHEN 432 THEN ME.dsEntFed
            ELSE EF.dsEntFed   -- 226/383
        END                                                                                     AS Entidad,
        CASE E.clSubServicio
            WHEN 420 THEN VMD.dsMunDel
            WHEN 377 THEN KMD.dsMunDel
            WHEN 376 THEN OMD.dsMunDel
            WHEN 403 THEN RMD.dsMunDel
            WHEN 404 THEN DMD.dsMunDel
            WHEN 432 THEN MMD.dsMunDel
            ELSE MD.dsMunDel   -- 226/383
        END                                                                                     AS Municipio,
        CAST(PE.FechaAsignacion AS DATE)                                                        AS FechaAsignacionProveedor,
        CASE E.clSubServicio
            WHEN 420 THEN NULL                                                                  -- s2_cPuntoVision no tiene fecha de cita
            WHEN 377 THEN CAST(CKP.FechaCita AS DATE)
            WHEN 376 THEN NULL                                                                  -- S2_SegundaOpinion no tiene fecha de cita
            WHEN 403 THEN CAST(REM.FechaIniciio AS DATE)                                         -- nombre real de la columna (con doble "i")
            WHEN 404 THEN CAST(ED.FechaInicio AS DATE)
            WHEN 432 THEN NULL                                                                  -- s2_EnvioDeMedicamentos no tiene fecha de cita
            ELSE CAST(RM.Cita AS DATE)   -- 226/383
        END                                                                                     AS FechaCita,
        E.Telefono1                                                                             AS Telefono,
        E.Email                                                                                 AS Email
    FROM dbo.Expediente E
    INNER JOIN dbo.cServicio S              ON S.clServicio = E.clServicio
    INNER JOIN dbo.cSubServicio SS           ON SS.clSubServicio = E.clSubServicio
    INNER JOIN dbo.cCuenta C                 ON C.clCuenta = E.clCuenta
    INNER JOIN dbo.cUsrApp U                 ON U.clUsrApp = E.clUsrApp
    -- IMPORTANTE: las 7 tablas de subsistema de abajo NO son únicas por
    -- clExpediente -- confirmado contra la base real que varias pueden
    -- tener 2, 3 e incluso 5 filas para el mismo expediente (capturas
    -- repetidas/corregidas). Un LEFT JOIN normal multiplicaría la fila del
    -- expediente por cada una de esas filas -- se usa OUTER APPLY + TOP 1
    -- para quedarnos con una sola (la más reciente por FechaAp).
    --
    -- Consulta Médica en Consultorio (383): subsistema dbo.S2_ReferciasMedicas.
    OUTER APPLY (
        SELECT TOP 1 RM0.*
        FROM dbo.S2_ReferciasMedicas RM0
        WHERE RM0.clExpediente = E.clExpediente
        ORDER BY RM0.FechaAp DESC
    ) RM
    LEFT JOIN dbo.cEntFed EF                 ON EF.CodEnt = RM.CodEnt
    LEFT JOIN dbo.cMunDel MD                 ON MD.CodEnt = RM.CodEnt AND MD.CodMD = RM.CodMD
    LEFT JOIN dbo.cEspecialidad ESP          ON ESP.clEspecialidad = RM.clEspecialidad
    -- Plan Visión (420): subsistema dbo.s2_cPuntoVision.
    OUTER APPLY (
        SELECT TOP 1 PV0.*
        FROM dbo.s2_cPuntoVision PV0
        WHERE PV0.clExpediente = E.clExpediente
        ORDER BY PV0.FechaAp DESC
    ) PV
    LEFT JOIN dbo.s2_cPaqueteDescPuntoVision PPV ON PPV.clPaqueteDesc = PV.clPaquete
    LEFT JOIN dbo.cEntFed VE                 ON VE.CodEnt = PV.CodEnt
    LEFT JOIN dbo.cMunDel VMD                ON VMD.CodEnt = PV.CodEnt AND VMD.CodMD = PV.CodMD
    -- Check Up (377): subsistema dbo.Check_Up.
    OUTER APPLY (
        SELECT TOP 1 CKP0.*
        FROM dbo.Check_Up CKP0
        WHERE CKP0.clExpediente = E.clExpediente
        ORDER BY CKP0.FechaAp DESC, CKP0.clCheckUp DESC
    ) CKP
    LEFT JOIN dbo.cPerfilCheckUp PKU         ON PKU.clPerfil = CKP.clCheckUpTipo
    LEFT JOIN dbo.cEntFed KE                 ON KE.CodEnt = CKP.CodEnt
    LEFT JOIN dbo.cMunDel KMD                ON KMD.CodEnt = CKP.CodEnt AND KMD.CodMD = CKP.CodMD
    -- Segunda Opinión (376): subsistema dbo.S2_SegundaOpinion (OJO: su columna de
    -- entidad se llama "ConEnt", no "CodEnt" como en las demás tablas).
    OUTER APPLY (
        SELECT TOP 1 SO0.*
        FROM dbo.S2_SegundaOpinion SO0
        WHERE SO0.clExpediente = E.clExpediente
        ORDER BY SO0.FechaAp DESC
    ) SO
    LEFT JOIN dbo.cEntFed OE                 ON OE.CodEnt = SO.ConEnt
    LEFT JOIN dbo.cMunDel OMD                ON OMD.CodEnt = SO.ConEnt AND OMD.CodMD = SO.CodMD
    -- Renta de Equipo Médico (403): subsistema dbo.s2_RentaEquipoMedico.
    OUTER APPLY (
        SELECT TOP 1 REM0.*
        FROM dbo.s2_RentaEquipoMedico REM0
        WHERE REM0.clExpediente = E.clExpediente
        ORDER BY REM0.FechaAp DESC, REM0.clRentaEquipoMedico DESC
    ) REM
    LEFT JOIN dbo.cEntFed RE                 ON RE.CodEnt = REM.CodEnt
    LEFT JOIN dbo.cMunDel RMD                ON RMD.CodEnt = REM.CodEnt AND RMD.CodMD = REM.CodMD
    -- Enfermería a Domicilio (404): subsistema dbo.s2_EnfermeriaDomicilio.
    OUTER APPLY (
        SELECT TOP 1 ED0.*
        FROM dbo.s2_EnfermeriaDomicilio ED0
        WHERE ED0.clExpediente = E.clExpediente
        ORDER BY ED0.FechaAp DESC, ED0.clEnfermeriaDomicilio DESC
    ) ED
    LEFT JOIN dbo.cEntFed DE                 ON DE.CodEnt = ED.CodEnt
    LEFT JOIN dbo.cMunDel DMD                ON DMD.CodEnt = ED.CodEnt AND DMD.CodMD = ED.CodMd
    -- Envío de Medicamentos (432): subsistema dbo.s2_EnvioDeMedicamentos.
    OUTER APPLY (
        SELECT TOP 1 EM0.*
        FROM dbo.s2_EnvioDeMedicamentos EM0
        WHERE EM0.clExpediente = E.clExpediente
        ORDER BY EM0.FechaAp DESC
    ) EM
    LEFT JOIN dbo.cEntFed ME                 ON ME.CodEnt = EM.CodEnt
    LEFT JOIN dbo.cMunDel MMD                ON MMD.CodEnt = EM.CodEnt AND MMD.CodMD = EM.CodMD
    LEFT JOIN dbo.ProveedorxExpediente PE    ON PE.clExpediente = E.clExpediente AND PE.clEstatus = 3
    WHERE E.clEstatus = 0                                        -- "sin proveedor médico asignado"
        -- Regla agregada: dbo.SeguimientoProveedor es la bitácora real de
        -- cambios de estatus de la asignación, vinculada a dbo.Expediente por
        -- clExpediente. E.clEstatus=0 puede no actualizarse a tiempo del lado
        -- del sistema central, así que un expediente NO cuenta como "sin
        -- proveedor" si YA existe algún registro con clEstatus=3 en la
        -- bitácora (no importa el estatus actual/más reciente, basta con que
        -- haya existido ese registro alguna vez).
        AND NOT EXISTS (
              SELECT 1
              FROM dbo.SeguimientoProveedor SP
              WHERE SP.clExpediente = E.clExpediente
                AND SP.clEstatus = 3
            )
        AND E.clSubServicio IN (226, 376, 377, 383, 403, 404, 420, 432)   -- subservicios que maneja esta pantalla
' + @filtros + N'
        -- El expediente solo cuenta si ya tiene su fila en la tabla del
        -- subsistema que le corresponde según su subservicio (si no,
        -- el sistema central todavía no lo terminó de registrar del lado de ese
        -- subsistema).
        AND (
              (E.clSubServicio = 420 AND PV.clExpediente IS NOT NULL)
              OR (E.clSubServicio = 377 AND CKP.clExpediente IS NOT NULL)
              OR (E.clSubServicio IN (226, 383) AND RM.clExpediente IS NOT NULL)
              OR (E.clSubServicio = 403 AND REM.clExpediente IS NOT NULL)
              OR (E.clSubServicio = 404 AND ED.clExpediente IS NOT NULL)
              OR (E.clSubServicio = 432 AND EM.clExpediente IS NOT NULL)
              -- 376 (Segunda Opinión) NO exige fila en S2_SegundaOpinion: esa tabla
              -- dejó de recibir registros nuevos desde diciembre de 2021 (confirmado
              -- contra la base real), mientras que el sistema central sigue abriendo expedientes de
              -- este subservicio con normalidad hasta la fecha. Exigir la fila oculta
              -- TODOS los casos actuales -- queda pendiente confirmar con negocio/sistema central
              -- si esos datos (NombreBeneficiario, entidad, municipio) migraron a otra
              -- tabla; mientras tanto, el expediente se muestra igual, con esos campos
              -- en NULL si no hay fila.
              OR (E.clSubServicio = 376)
            )
    ORDER BY E.clExpediente DESC
    OPTION (RECOMPILE);   -- queda por si el filtro de @Cuenta (tabla variable,
    -- estimación de cardinalidad genérica) necesita un plan ajustado a su
    -- tamaño real en esa ejecución; el resto de los parámetros ya no lo
    -- necesita porque el texto dinámico de arriba solo incluye las
    -- condiciones que de verdad aplican en esta llamada.
';

    EXEC sp_executesql
        @sql,
        N'@p_clExpediente INT, @p_fechaInicio DATE, @p_fechaFinExclusiva DATETIME, @p_clServicio INT, @p_clSubServicio INT, @p_Cuenta dbo.IntList READONLY',
        @p_clExpediente       = @clExpediente,
        @p_fechaInicio        = @fechaInicio,
        @p_fechaFinExclusiva  = @fechaFinExclusiva,
        @p_clServicio         = @clServicio,
        @p_clSubServicio      = @clSubServicio,
        @p_Cuenta             = @Cuenta;
END
GO
